defmodule PhoenixKitBilling.Web.OrderFormCurrencyTest do
  @moduledoc """
  The currency select of the order form. A select whose options lack the value it
  holds shows the first option, and saving stores that one.

  The submits here carry no currency of their own, so the test client sends what a
  browser would: the selected option, else the first one.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Currency

  @form "form[phx-submit='save']"
  @select "select[name='order[currency]']"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    PhoenixKit.Cache.clear(:billing_currencies)
    # The cache outlives the sandbox rollback.
    on_exit(fn -> PhoenixKit.Cache.clear(:billing_currencies) end)

    user = fixture_user()

    {:ok, _profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace"
      })

    %{conn: put_test_scope(conn, fake_scope()), user: user}
  end

  defp create_currency(code) do
    {:ok, currency} =
      Billing.create_currency(%{code: code, name: "Currency #{code}", symbol: code})

    currency
  end

  defp disable(currency) do
    {:ok, currency} = Billing.update_currency(currency, %{enabled: false})
    currency
  end

  defp order_in(user, code) do
    {:ok, order} =
      Billing.create_order(user, %{
        "total" => Decimal.new("10.00"),
        "currency" => code,
        "billing_snapshot" => %{"email" => "g@example.com"},
        "line_items" => [%{"name" => "Item", "total" => "10.00"}]
      })

    order
  end

  defp edit(conn, order) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/#{order.uuid}/edit")
    view
  end

  defp save_notes(view) do
    view |> form(@form, %{"order" => %{"notes" => "a note"}}) |> render_submit()
  end

  defp offered(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#{@select} option")
    |> LazyHTML.attribute("value")
  end

  defp selected?(view, code),
    do: has_element?(view, "#{@select} option[value='#{code}'][selected]")

  describe "a stored order" do
    test "keeps a currency that was disabled since", %{conn: conn, user: user} do
      currency = create_currency("SEK")
      order = order_in(user, "SEK")
      disable(currency)

      view = edit(conn, order)
      save_notes(view)

      stored = Billing.get_order!(order.uuid)
      assert stored.notes == "a note"
      assert stored.currency == "SEK"
    end

    test "keeps a currency the table no longer has", %{conn: conn, user: user} do
      order = order_in(user, "XTS")

      view = edit(conn, order)
      save_notes(view)

      assert Billing.get_order!(order.uuid).currency == "XTS"

      view = edit(conn, order)
      assert selected?(view, "XTS")
      assert has_element?(view, "#{@select} option[value='XTS']", "XTS")
    end

    test "names its disabled currency after the enabled ones", %{conn: conn, user: user} do
      currency = create_currency("SEK")
      order = order_in(user, "SEK")
      disable(currency)

      view = edit(conn, order)

      enabled = Enum.map(Billing.list_currencies(enabled: true), & &1.code)
      assert offered(view) == enabled ++ ["SEK"]
      assert selected?(view, "SEK")
      assert has_element?(view, "#{@select} option[value='SEK']", "SEK - Currency SEK")
    end

    test "lists an enabled currency once", %{conn: conn, user: user} do
      create_currency("SEK")
      order = order_in(user, "SEK")

      view = edit(conn, order)

      assert offered(view) == Enum.map(Billing.list_currencies(enabled: true), & &1.code)
      assert selected?(view, "SEK")
    end

    test "is not offered a disabled currency it does not have", %{conn: conn, user: user} do
      "SEK" |> create_currency() |> disable()
      order = order_in(user, "EUR")

      view = edit(conn, order)

      refute "SEK" in offered(view)
    end

    test "still offers its currency after a save that was refused", %{conn: conn, user: user} do
      currency = create_currency("SEK")
      order = order_in(user, "SEK")
      disable(currency)

      view = edit(conn, order)
      render_hook(view, "save", %{"order" => %{"currency" => "EURO"}})

      assert "SEK" in offered(view)
      refute "EURO" in offered(view)
    end

    # The form has no phx-change, so a rejoin after a lost connection renders it
    # from the stored order, as a second visit does.
    test "has its currency selected on a second visit", %{conn: conn, user: user} do
      currency = create_currency("SEK")
      order = order_in(user, "SEK")
      disable(currency)

      conn |> edit(order) |> render()
      view = edit(conn, order)

      assert selected?(view, "SEK")
    end

    test "written in lowercase is offered apart from the listed one", %{conn: conn, user: user} do
      order = order_in(user, "eur")

      view = edit(conn, order)

      assert has_element?(view, "#{@select} option[value='eur']", "eur")
      refute has_element?(view, "#{@select} option[value='eur']", "Euro")
      save_notes(view)
      assert Billing.get_order!(order.uuid).currency == "eur"
    end
  end

  describe "a form opened before another admin changed the currency" do
    # The order carries a discount, so that a line below it makes a save refused.
    defp discounted_order(user) do
      {:ok, order} =
        Billing.create_order(user, %{
          "total" => Decimal.new("5.00"),
          "discount_amount" => Decimal.new("5.00"),
          "currency" => "EUR",
          "billing_snapshot" => %{"email" => "g@example.com"},
          "line_items" => [%{"name" => "Item", "unit_price" => "10.00", "total" => "10.00"}]
        })

      order
    end

    defp changed_elsewhere(order, code) do
      {:ok, _} = Billing.update_order(Billing.get_order!(order.uuid), %{"currency" => code})
    end

    defp save(view, order_params, price \\ "10.00") do
      view
      |> form(@form, %{"order" => order_params, "line_item_0_price" => price})
      |> render_submit()
    end

    # The line at 1.00 leaves the total below zero; with a currency changed
    # elsewhere the save is refused before that, over the currency.
    defp refused(view, order_params, why \\ "below zero") do
      html = save(view, order_params, "1.00")
      assert html =~ why
    end

    defp stored(order), do: Billing.get_order!(order.uuid)

    test "keeps the other admin's currency", %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)
      changed_elsewhere(order, "USD")

      save(view, %{"notes" => "a note"})

      assert %{notes: "a note", currency: "USD"} = stored(order)
    end

    test "changes the currency the operator picked", %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)

      save(view, %{"currency" => "GBP"})

      assert stored(order).currency == "GBP"
    end

    test "keeps the picked currency through a refused save", %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)

      refused(view, %{"currency" => "GBP"})
      save(view, %{"notes" => "a note"})

      assert %{notes: "a note", currency: "GBP"} = stored(order)
    end

    test "changes it back when picked so after a refused save", %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)

      refused(view, %{"currency" => "GBP"})
      changed_elsewhere(order, "USD")
      save(view, %{"currency" => "EUR"})

      assert stored(order).currency == "EUR"
    end

    # This refusal leaves the form as it was.
    test "changes it back after a refusal over an open invoice", %{conn: conn, user: user} do
      order = discounted_order(user)
      {:ok, invoice} = Billing.create_invoice_from_order(Billing.get_order!(order.uuid))
      view = edit(conn, order)

      assert save(view, %{"currency" => "GBP"}) =~ "invoice"
      assert stored(order).currency == "EUR"

      {:ok, _} = Billing.void_invoice(invoice)
      changed_elsewhere(order, "USD")
      save(view, %{"currency" => "EUR"})

      assert stored(order).currency == "EUR"
    end

    # The refused save shows the order as it is stored now.
    test "shows the stored currency after a refused save, and keeps it",
         %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)
      changed_elsewhere(order, "USD")

      refused(view, %{}, "currency of this order was changed")
      assert selected?(view, "USD")
      save(view, %{"notes" => "a note"})

      assert %{notes: "a note", currency: "USD"} = stored(order)
    end

    # The select could not show it with the options of the first load.
    test "shows a currency disabled since, after a refused save", %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)
      currency = create_currency("SEK")
      changed_elsewhere(order, "SEK")
      disable(currency)

      refused(view, %{}, "currency of this order was changed")

      assert selected?(view, "SEK")
    end

    test "takes a currency picked over the one the refused save showed",
         %{conn: conn, user: user} do
      order = discounted_order(user)
      view = edit(conn, order)
      changed_elsewhere(order, "USD")

      refused(view, %{}, "currency of this order was changed")
      save(view, %{"currency" => "EUR"})

      assert stored(order).currency == "EUR"
    end
  end

  test "an order that is not there leads back to the list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: to}}} =
             live(conn, "/en/admin/billing/orders/#{Ecto.UUID.generate()}/edit")

    assert to =~ "/admin/billing/orders"
  end

  # A price typed under one currency must not be saved as a price in another.
  describe "amounts typed in a form opened before the currency changed" do
    @changed "currency of this order was changed"

    defp priced_order(user) do
      {:ok, order} =
        Billing.create_order(user, %{
          "subtotal" => "100.00",
          "total" => "100.00",
          "currency" => "EUR",
          "billing_snapshot" => %{"email" => "g@example.com"},
          "line_items" => [
            %{"name" => "Item", "quantity" => 1, "unit_price" => "100.00", "total" => "100.00"}
          ]
        })

      order
    end

    defp stale_form(conn, user) do
      order = priced_order(user)
      view = edit(conn, order)
      {:ok, _} = Billing.update_order(Billing.get_order!(order.uuid), %{"currency" => "USD"})
      {view, order}
    end

    defp submit(view, params), do: view |> form(@form, params) |> render_submit()

    defp amounts(order) do
      order = Billing.get_order!(order.uuid)
      {Decimal.to_string(order.total), order.currency, order.notes}
    end

    test "are not saved, and what was typed stays for a second save", %{conn: conn, user: user} do
      {view, order} = stale_form(conn, user)

      html = submit(view, %{"line_item_0_price" => "120.00", "order" => %{"notes" => "typed"}})

      assert html =~ @changed
      assert amounts(order) == {"100.00", "USD", nil}
      assert selected?(view, "USD")
      assert has_element?(view, "input[name='line_item_0_price'][value='120.00']")
      assert has_element?(view, "textarea[name='order[notes]']", "typed")

      submit(view, %{})

      assert amounts(order) == {"120.00", "USD", "typed"}
    end

    test "of a changed quantity alone are not saved either", %{conn: conn, user: user} do
      {view, order} = stale_form(conn, user)

      assert submit(view, %{"line_item_0_qty" => "2"}) =~ @changed

      assert amounts(order) == {"100.00", "USD", nil}
    end

    test "are saved at once with a currency the operator picked", %{conn: conn, user: user} do
      {view, order} = stale_form(conn, user)

      submit(view, %{"line_item_0_price" => "120.00", "order" => %{"currency" => "GBP"}})

      assert amounts(order) == {"120.00", "GBP", nil}
    end

    test "do not stand in the way of a note alone", %{conn: conn, user: user} do
      {view, order} = stale_form(conn, user)

      submit(view, %{"order" => %{"notes" => "a note"}})

      assert amounts(order) == {"100.00", "USD", "a note"}
    end
  end

  describe "a currency the form does not offer" do
    test "is not saved on a stored order", %{conn: conn, user: user} do
      "SEK" |> create_currency() |> disable()
      order = order_in(user, "EUR")

      for code <- ["XTS", "SEK"] do
        view = edit(conn, order)
        render_hook(view, "save", %{"order" => %{"currency" => code, "notes" => "forged"}})

        assert %{currency: "EUR", notes: nil} = Billing.get_order!(order.uuid)
      end
    end

    test "keeps what was typed, and sends the pick made after it", %{conn: conn, user: user} do
      order = order_in(user, "EUR")
      view = edit(conn, order)

      render_hook(view, "save", %{
        "order" => %{"currency" => "XTS", "notes" => "typed"},
        "line_item_0_price" => "12.00"
      })

      assert has_element?(view, "textarea[name='order[notes]']", "typed")
      assert has_element?(view, "input[name='line_item_0_price'][value='12.00']")

      # The currency the form showed at first, picked now that another admin moved on.
      {:ok, _} = Billing.update_order(Billing.get_order!(order.uuid), %{"currency" => "USD"})
      view |> form(@form, %{"order" => %{"currency" => "EUR"}}) |> render_submit()

      assert %{currency: "EUR", notes: "typed"} = Billing.get_order!(order.uuid)
    end

    test "creates no order", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")
      view |> element("select[name='user_uuid']") |> render_change(%{"user_uuid" => user.uuid})

      render_hook(view, "save", %{"order" => %{"currency" => "XTS"}})

      assert Billing.list_user_orders(user.uuid) == []
      assert has_element?(view, "label.select-error")
    end
  end

  describe "a new order" do
    defp new_order_view(conn, user) do
      {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")

      view
      |> element("select[name='user_uuid']")
      |> render_change(%{"user_uuid" => user.uuid})

      view
    end

    defp disable_base_currency do
      import Ecto.Query

      {1, _} =
        Currency
        |> where([c], c.is_default)
        |> PhoenixKit.RepoHelper.repo().update_all(set: [enabled: false])

      PhoenixKit.Cache.clear(:billing_currencies)
    end

    defp submit_line(view) do
      view
      |> form(@form, %{
        "line_item_0_name" => "Widget",
        "line_item_0_qty" => "1",
        "line_item_0_price" => "10.00"
      })
      |> render_submit()
    end

    test "starts in the base currency, without a prompt", %{conn: conn, user: user} do
      view = new_order_view(conn, user)

      assert selected?(view, "EUR")
      refute has_element?(view, "#{@select} option[value='']")
    end

    test "asks for a currency when the base one is not enabled", %{conn: conn, user: user} do
      disable_base_currency()
      view = new_order_view(conn, user)

      refute "EUR" in offered(view)
      submit_line(view)

      assert Billing.list_user_orders(user.uuid) == []
      assert has_element?(view, "#{@select}[required] option[value='']")
    end

    test "takes the currency picked from the prompt", %{conn: conn, user: user} do
      disable_base_currency()
      view = new_order_view(conn, user)

      view
      |> form(@form, %{
        "order" => %{"currency" => "USD"},
        "line_item_0_name" => "Widget",
        "line_item_0_qty" => "1",
        "line_item_0_price" => "10.00"
      })
      |> render_submit()

      assert [%{currency: "USD"}] = Billing.list_user_orders(user.uuid)
    end
  end
end
