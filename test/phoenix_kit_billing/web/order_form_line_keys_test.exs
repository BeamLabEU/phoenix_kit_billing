defmodule PhoenixKitBilling.Web.OrderFormLineKeysTest do
  @moduledoc """
  The admin order form edits four fields of a line: name, description, quantity
  and unit price. A stored line carries more than that - the code that placed
  the order wrote its type, item identity, chosen options, tax and shipping
  flags there, and other modules read them later (stock write-off, order pages,
  exports). Saving the form keeps all of it.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  # The shape a storefront checkout stores: a product line with options, and a
  # shipping line paid to the carrier on delivery.
  @product_line %{
    "name" => "Vase",
    "description" => "vase (Size: M)",
    "quantity" => 2,
    "unit_price" => "10.00",
    "total" => "20.00",
    "type" => "product",
    "sku" => "VASE-1",
    "catalogue_item_uuid" => "0199b5a4-7c1e-7000-8000-000000000001",
    "selected_specs" => %{"size" => "M"},
    "selected_spec_keys" => %{"size" => "m"},
    "base_unit_price" => "10.00",
    "requires_shipping" => true,
    "price_unit" => "piece",
    "price_on_request" => false,
    "taxable" => false
  }

  @shipping_line %{
    "name" => "Courier",
    "description" => "Paid to the courier",
    "quantity" => 1,
    "unit_price" => "0",
    "total" => "0",
    "type" => "shipping",
    "pay_on_delivery" => true,
    "destination_label" => "Tallinn",
    "eta" => "2-3 days"
  }

  @plain_keys ~w(description name quantity total unit_price)

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    %{conn: put_test_scope(conn, fake_scope()), user: fixture_user()}
  end

  defp order_with(user, lines) do
    {:ok, order} =
      Billing.create_order(user, %{
        "total" => Decimal.new("20.00"),
        "currency" => "EUR",
        "status" => "pending",
        "billing_snapshot" => %{"email" => "g@example.com"},
        "line_items" => lines
      })

    order
  end

  defp edit(conn, order) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/#{order.uuid}/edit")
    view
  end

  # What the browser does when the admin leaves an input.
  defp type_into(view, row, input, value) do
    view
    |> element("input[name='line_item_#{row}_#{input}']")
    |> render_blur(%{"value" => value})
  end

  defp saved_lines(order), do: order.uuid |> Billing.get_order!() |> Map.fetch!(:line_items)

  # A save writes the two money strings in the form's own spelling ("10.00"
  # comes back as "10"), so they are compared by value; every other key exactly.
  defp by_value(lines) do
    Enum.map(lines, fn line ->
      line
      |> Map.update!("unit_price", &canonical/1)
      |> Map.update!("total", &canonical/1)
    end)
  end

  defp canonical(amount),
    do: amount |> Decimal.new() |> Decimal.normalize() |> Decimal.to_string(:normal)

  test "saving a note only keeps every line as it was", %{conn: conn, user: user} do
    order = order_with(user, [@product_line, @shipping_line])
    view = edit(conn, order)

    render_hook(view, "save", %{"order" => %{"notes" => "call before delivery"}})

    assert Billing.get_order!(order.uuid).notes == "call before delivery"
    assert by_value(saved_lines(order)) == by_value([@product_line, @shipping_line])
  end

  test "changing a quantity changes only that line's quantity and total", %{
    conn: conn,
    user: user
  } do
    order = order_with(user, [@product_line, @shipping_line])
    view = edit(conn, order)

    type_into(view, 0, "qty", "3")
    render_hook(view, "save", %{"order" => %{}})

    assert by_value(saved_lines(order)) ==
             by_value([%{@product_line | "quantity" => 3, "total" => "30.00"}, @shipping_line])
  end

  test "a line added in the form has the plain shape", %{conn: conn, user: user} do
    order = order_with(user, [@product_line])
    view = edit(conn, order)

    render_click(view, "add_line_item")
    type_into(view, 1, "name", "Gift wrap")
    type_into(view, 1, "price", "3.00")
    render_hook(view, "save", %{"order" => %{}})

    assert [kept, added] = by_value(saved_lines(order))
    assert [kept] == by_value([@product_line])

    assert added == %{
             "name" => "Gift wrap",
             "description" => "",
             "quantity" => 1,
             "unit_price" => "3",
             "total" => "3"
           }
  end

  test "a line added after a removal does not take over another line", %{conn: conn, user: user} do
    order = order_with(user, [@shipping_line, @product_line])
    view = edit(conn, order)

    render_click(view, "remove_line_item", %{"id" => "0"})
    render_click(view, "add_line_item")
    # The new row gets a number the kept row does not have.
    type_into(view, 2, "name", "Gift wrap")
    render_hook(view, "save", %{"order" => %{}})

    assert [kept, added] = by_value(saved_lines(order))
    assert [kept] == by_value([@product_line])
    assert added["name"] == "Gift wrap"
    assert added |> Map.keys() |> Enum.sort() == @plain_keys
  end

  test "a forged field name cannot overwrite what the line carries", %{conn: conn, user: user} do
    order = order_with(user, [@product_line])
    view = edit(conn, order)

    render_hook(view, "update_line_item", %{"id" => "0", "field" => "stored", "value" => "x"})
    render_hook(view, "update_line_item", %{"id" => "0", "field" => "id", "value" => "x"})
    render_hook(view, "save", %{"order" => %{}})

    assert by_value(saved_lines(order)) == by_value([@product_line])
  end

  describe "a new unit price" do
    # `price_on_request` and `pay_on_delivery` say the line has no amount to
    # show. Pages print the label in place of the figure, so an amount the
    # admin enters must not stay hidden behind them.
    test "turns off the flags that say the line has no amount", %{conn: conn, user: user} do
      on_request = %{@product_line | "unit_price" => "0", "total" => "0"}
      on_request = %{on_request | "price_on_request" => true}
      order = order_with(user, [on_request, @shipping_line])
      view = edit(conn, order)

      type_into(view, 0, "price", "12.50")
      type_into(view, 1, "price", "4")
      render_hook(view, "save", %{"order" => %{}})

      priced = %{"unit_price" => "12.50", "total" => "25.00"}
      delivered = %{"unit_price" => "4", "total" => "4"}

      assert by_value(saved_lines(order)) ==
               by_value([
                 Map.merge(%{on_request | "price_on_request" => false}, priced),
                 Map.merge(%{@shipping_line | "pay_on_delivery" => false}, delivered)
               ])
    end

    test "the same amount written another way keeps them", %{conn: conn, user: user} do
      order = order_with(user, [@shipping_line])
      view = edit(conn, order)

      type_into(view, 0, "price", "0,00")
      render_hook(view, "save", %{"order" => %{}})

      assert [%{"pay_on_delivery" => true, "type" => "shipping"}] = saved_lines(order)
    end
  end
end
