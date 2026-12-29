defmodule PhoenixKitBilling.Web.ListFiltersAddressTest do
  @moduledoc """
  The admin lists given a search or a filter that is no text, by the address or by an
  event, and the page links of a list opened with its own page size.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email)), user: user}
  end

  # Each list with the filters it reads from the address.
  @lists [
    {"invoices", ["search", "status"]},
    {"orders", ["search", "status"]},
    {"transactions", ["search", "type", "payment_method"]},
    {"profiles", ["search", "type"]},
    {"subscriptions", ["search", "status"]}
  ]

  for {list, filters} <- @lists,
      filter <- filters,
      query <- ["#{filter}[a]=b", "#{filter}[]=x", "#{filter}=%00"] do
    test "#{list} opens with ?#{query}", %{conn: conn} do
      assert {:ok, _view, _html} =
               live(conn, "/en/admin/billing/#{unquote(list)}?#{unquote(query)}")
    end
  end

  # What a client can send in place of the text of a filter or a page number.
  @map %{"a" => "b"}
  @events [
    {"invoices", "filter", %{"search" => @map, "status" => ["x"]}},
    {"invoices", "page_change", %{"page" => @map}},
    {"invoices", "show_trash", %{"trash" => ["1"]}},
    {"orders", "filter", %{"search" => ["x"], "status" => @map}},
    {"orders", "page_change", %{"page" => ["2"]}},
    {"orders", "show_trash", %{"trash" => @map}},
    {"transactions", "filter", %{"search" => @map, "type" => ["x"]}},
    {"transactions", "filter", %{"payment_method" => @map}},
    {"transactions", "page_change", %{"page" => @map}},
    {"profiles", "filter", %{"search" => ["x"], "type" => @map}},
    {"profiles", "page_change", %{"page" => ["2"]}},
    {"subscriptions", "filter_status", %{"status" => ["x"]}},
    {"subscriptions", "search", %{"search" => @map}}
  ]

  for {list, event, params} <- @events do
    test "#{list} takes #{event} with #{inspect(Map.keys(params))} that is no text",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/admin/billing/#{unquote(list)}")

      render_hook(view, unquote(event), unquote(Macro.escape(params)))

      assert_patch(view)
      # An empty list draws no filter form, so the page header stands for the page.
      assert has_element?(view, "header")
    end
  end

  test "the first page of the profiles leaves no page in the address", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/admin/billing/profiles")

    render_hook(view, "page_change", %{"page" => "1"})

    assert_patch(view, "/admin/billing/profiles")
  end

  defp times(count, make), do: Enum.each(1..count, fn _ -> make.() end)

  defp seed("orders", count, user) do
    times(count, fn ->
      {:ok, _} =
        Billing.create_order(user.uuid, %{
          "total" => Decimal.new("9.00"),
          "currency" => "EUR",
          "billing_snapshot" => %{"email" => "g@example.com"}
        })
    end)
  end

  defp seed("invoices", count, user) do
    times(count, fn ->
      {:ok, _} = Billing.create_invoice(user.uuid, %{total: Decimal.new("9.00"), currency: "EUR"})
    end)
  end

  defp seed("transactions", count, user) do
    times(count, fn ->
      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{total: Decimal.new("9.00"), currency: "EUR"})

      {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)

      {:ok, _} =
        Billing.record_payment(invoice, %{amount: "9.00", payment_method: "bank"}, user.uuid)
    end)
  end

  defp seed("profiles", count, user) do
    times(count, fn ->
      {:ok, _} =
        Billing.create_billing_profile(user, %{
          "type" => "individual",
          "first_name" => "Ada",
          "last_name" => "Lovelace"
        })
    end)
  end

  # These take their page size from the address; eleven rows are two pages of ten.
  for list <- ["orders", "invoices", "transactions"] do
    test "the page links of #{list} keep the page size", %{conn: conn, user: user} do
      seed(unquote(list), 11, user)

      {:ok, view, _html} = live(conn, "/en/admin/billing/#{unquote(list)}?per_page=10")

      assert has_element?(view, ~s|a[href*="page=2"][href*="per_page=10"]|)
    end
  end

  # The profiles list has its one page size of 25.
  for {list, rows, size} <- [
        {"orders", 11, "&per_page=10"},
        {"invoices", 11, "&per_page=10"},
        {"transactions", 11, "&per_page=10"},
        {"profiles", 26, ""}
      ] do
    test "a page past the end of #{list} shows the last one", %{conn: conn, user: user} do
      seed(unquote(list), unquote(rows), user)

      {:ok, view, _html} =
        live(conn, "/en/admin/billing/#{unquote(list)}?page=99#{unquote(size)}")

      assert has_element?(view, "a.btn-active", "2")
      assert has_element?(view, ~s|a[href*="page=1"]|)
    end
  end
end
