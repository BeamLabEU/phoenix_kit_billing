defmodule PhoenixKitBilling.Web.TaxRateSettingLvsTest do
  @moduledoc """
  A default tax rate that cannot be read: the settings page says so and refuses to
  store one, and the New Order form does not save an order that would take it.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Test.Repo

  @rate "billing_default_tax_rate"
  @settings_path "/en/admin/settings/billing"
  @unreadable_on_settings "The saved tax rate cannot be read"
  @unreadable_on_order "The default tax rate in billing settings cannot be read"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_tax_enabled", "true")
    Settings.update_setting(@rate, "0")
    Settings.update_setting("billing_invoice_prefix", "INV")

    on_exit(fn ->
      Settings.update_setting("billing_tax_enabled", "false")
      Settings.update_setting(@rate, "0")
    end)

    %{conn: put_test_scope(conn, fake_scope())}
  end

  defp submit_rate(conn, rate) do
    {:ok, view, _html} = live(conn, @settings_path)

    view
    |> form("form[phx-submit=save_general]", %{"tax_rate" => rate, "invoice_prefix" => "NEW"})
    |> render_submit()
  end

  describe "the settings page" do
    test "says at the field that a stored rate cannot be read", %{conn: conn} do
      for stored <- ["abc", "200", "-5"] do
        Settings.update_setting(@rate, stored)
        {:ok, _view, html} = live(conn, @settings_path)

        assert html =~ @unreadable_on_settings
        assert html =~ ~s(value="#{stored}")
      end
    end

    test "says nothing of a rate it can read, or of none", %{conn: conn} do
      for stored <- ["", "0", "24", "24,5"] do
        Settings.update_setting(@rate, stored)
        {:ok, _view, html} = live(conn, @settings_path)

        refute html =~ @unreadable_on_settings
      end
    end

    test "shows a rate stored with a percent sign as the number", %{conn: conn} do
      Settings.update_setting(@rate, "20%")
      {:ok, view, html} = live(conn, @settings_path)

      refute html =~ @unreadable_on_settings
      assert has_element?(view, ~s|input[name="tax_rate"][value="20"]|)
    end

    test "refuses a rate that is not a number, and writes nothing", %{conn: conn} do
      for typed <- ["abc", "20%", "1e1"] do
        html = submit_rate(conn, typed)

        assert html =~ "Tax rate must be a number from 0 to 100"
        refute html =~ "General settings saved"
        assert html =~ ~s(value="#{typed}")
        assert Settings.get_setting(@rate) == "0"
        assert Settings.get_setting("billing_invoice_prefix") == "INV"
      end
    end

    # The rate column holds four places of the fraction: two of the percentage.
    test "refuses a new rate with more than two decimal places", %{conn: conn} do
      for typed <- ["24.555", "0,001", "0.0000001"] do
        html = submit_rate(conn, typed)

        assert html =~ "Tax rate takes at most two decimal places"
        assert html =~ ~s(value="#{typed}")
        assert Settings.get_setting(@rate) == "0"
      end

      assert submit_rate(conn, "24.500") =~ "General settings saved"
      assert Settings.get_setting(@rate) == "24.5"
    end

    test "leaves a rate already stored with three decimals in force", %{conn: conn} do
      Settings.update_setting(@rate, "24.555")

      {:ok, _view, html} = live(conn, @settings_path)

      refute html =~ @unreadable_on_settings
      assert html =~ ~s(value="24.555")
      assert Decimal.equal?(Billing.get_tax_rate(), "0.24555")
    end

    # The rate is sent with the whole general form.
    test "saves the other fields while a three-decimal rate is left as it is", %{conn: conn} do
      Settings.update_setting(@rate, "24.555")

      assert submit_rate(conn, "24.555") =~ "General settings saved"
      assert Settings.get_setting("billing_invoice_prefix") == "NEW"
      assert Settings.get_setting(@rate) == "24.555"

      # The same number typed with a comma is not a new rate either.
      assert submit_rate(conn, "24,555") =~ "General settings saved"
      assert Settings.get_setting(@rate) == "24.555"

      assert submit_rate(conn, "24.556") =~ "Tax rate takes at most two decimal places"
      assert Settings.get_setting(@rate) == "24.555"
    end

    test "writes a rate stored with a comma or a percent sign back as a number",
         %{conn: conn} do
      for {stored, shown} <- [{"24,5", "24,5"}, {"24.5%", "24.5"}] do
        Settings.update_setting(@rate, stored)

        assert submit_rate(conn, shown) =~ "General settings saved"
        assert Settings.get_setting(@rate) == "24.5"
      end
    end

    # Each node has its own cache, which can hold what another node has since changed.
    test "writes the rate typed when this node's cache still holds it from before",
         %{conn: conn} do
      start_supervised!({PhoenixKit.Cache, name: :settings})
      Settings.update_setting(@rate, "24")
      assert Settings.get_setting_cached(@rate, "0") == "24"

      # Another node's write, which this node's cache has not heard of.
      Repo.query!("UPDATE phoenix_kit_settings SET value = '10' WHERE key = $1", [@rate])
      assert Settings.get_setting_cached(@rate, "0") == "24"

      assert submit_rate(conn, "24") =~ "General settings saved"
      assert Settings.get_setting(@rate) == "24"
    end

    test "keeps the field's error when another field refuses the save", %{conn: conn} do
      Settings.update_setting(@rate, "abc")
      {:ok, view, _html} = live(conn, @settings_path)

      html =
        view
        |> form("form[phx-submit=save_general]", %{"invoice_prefix" => " "})
        |> render_submit()

      assert html =~ "Number prefixes cannot be blank"
      assert html =~ "Tax rate must be a number from 0 to 100"
    end

    test "still takes a blank rate and a comma", %{conn: conn} do
      assert submit_rate(conn, "") =~ "General settings saved"
      assert Settings.get_setting(@rate) in ["", nil]

      assert submit_rate(conn, "24,5") =~ "General settings saved"
      assert Settings.get_setting(@rate) == "24.5"
    end
  end

  # A customer whose profile names the country, or none.
  defp customer(country) do
    user = fixture_user()

    {:ok, _profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace",
        "country" => country
      })

    user
  end

  defp new_order_for(conn, user) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")

    view
    |> element("select[name='user_uuid']")
    |> render_change(%{"user_uuid" => user.uuid})

    view
  end

  defp save(view) do
    render_hook(view, "save", %{
      "order" => %{"currency" => "EUR"},
      "line_item_0_name" => "Widget",
      "line_item_0_qty" => "1",
      "line_item_0_price" => "100.00"
    })
  end

  describe "the New Order form with an unreadable rate" do
    setup do
      Settings.update_setting(@rate, "abc")
      :ok
    end

    test "says so and saves nothing, when the order would take it", %{conn: conn} do
      user = customer(nil)
      view = new_order_for(conn, user)

      assert render(view) =~ @unreadable_on_order
      assert save(view) =~ "#{@unreadable_on_order}. Nothing was saved."
      assert Billing.list_user_orders(user.uuid) == []
    end

    test "saves an order that takes its country's rate, and says nothing", %{conn: conn} do
      user = customer("DE")
      view = new_order_for(conn, user)

      refute render(view) =~ @unreadable_on_order
      save(view)

      assert [order] = Billing.list_user_orders(user.uuid)
      assert Decimal.equal?(order.tax_rate, "0.19")
    end

    test "saves as before while tax is off", %{conn: conn} do
      Settings.update_setting("billing_tax_enabled", "false")
      user = customer(nil)
      view = new_order_for(conn, user)

      refute render(view) =~ @unreadable_on_order
      save(view)

      assert [order] = Billing.list_user_orders(user.uuid)
      assert Decimal.equal?(order.total, "100.00")
    end
  end

  describe "the New Order form with a readable rate" do
    for {stored, rate, total} <- [
          {"24", "0.24", "124.00"},
          {"24,5", "0.245", "124.50"},
          {"20%", "0.20", "120.00"}
        ] do
      test "takes #{inspect(stored)}", %{conn: conn} do
        Settings.update_setting(@rate, unquote(stored))
        user = customer(nil)

        conn |> new_order_for(user) |> save()

        assert [order] = Billing.list_user_orders(user.uuid)
        assert Decimal.equal?(order.tax_rate, unquote(rate))
        assert Decimal.equal?(order.total, unquote(total))
      end
    end
  end
end
