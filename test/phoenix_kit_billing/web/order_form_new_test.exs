defmodule PhoenixKitBilling.Web.OrderFormNewTest do
  @moduledoc """
  The admin New Order form: the tax a new order takes, and what an operator is
  told when the order cannot be created.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()

    {:ok, _profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace",
        "country" => "DE"
      })

    on_exit(fn -> Settings.update_setting("billing_tax_enabled", "false") end)

    %{conn: put_test_scope(conn, fake_scope()), user: user}
  end

  defp create_order(conn, user) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")

    view
    |> element("select[name='user_uuid']")
    |> render_change(%{"user_uuid" => user.uuid})

    render_hook(view, "save", %{
      "order" => %{"currency" => "EUR"},
      "line_item_0_name" => "Widget",
      "line_item_0_qty" => "1",
      "line_item_0_price" => "100.00"
    })

    [order] = Billing.list_user_orders(user.uuid)
    order
  end

  test "with tax off, a customer's country adds no tax", %{conn: conn, user: user} do
    Settings.update_setting("billing_tax_enabled", "false")

    order = create_order(conn, user)

    assert Decimal.equal?(order.tax_rate, 0)
    assert Decimal.equal?(order.total, "100.00")
  end

  test "with tax on, the customer's country rate applies", %{conn: conn, user: user} do
    Settings.update_setting("billing_tax_enabled", "true")

    order = create_order(conn, user)

    assert Decimal.equal?(order.tax_rate, "0.19")
    assert Decimal.equal?(order.total, "119.00")
  end

  test "creating without a customer says to pick one", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")

    html =
      render_hook(view, "save", %{
        "order" => %{"currency" => "EUR"},
        "line_item_0_name" => "Widget",
        "line_item_0_qty" => "1",
        "line_item_0_price" => "10.00"
      })

    assert html =~ "Please select a customer"
  end
end
