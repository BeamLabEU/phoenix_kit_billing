defmodule PhoenixKitBilling.Web.ListFiltersAddressTest do
  @moduledoc """
  The admin lists opened with a search or a filter that is no text, and the page
  links of a list opened with its own page size.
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
      query <- ["#{filter}[a]=b", "#{filter}[]=x", "#{filter}=%00", "#{filter}=%FF"] do
    test "#{list} opens with ?#{query}", %{conn: conn} do
      assert {:ok, _view, _html} =
               live(conn, "/en/admin/billing/#{unquote(list)}?#{unquote(query)}")
    end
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
