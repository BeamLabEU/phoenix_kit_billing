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

  defp order_with(user, lines, attrs \\ %{}) do
    {:ok, order} =
      Billing.create_order(
        user,
        Map.merge(
          %{
            "total" => Decimal.new("20.00"),
            "currency" => "EUR",
            "status" => "pending",
            "billing_snapshot" => %{"email" => "g@example.com"},
            "line_items" => lines
          },
          attrs
        )
      )

    order
  end

  defp totals(order) do
    order = Billing.get_order!(order.uuid)

    Map.new(~w(subtotal discount_amount tax_rate tax_amount total)a, fn key ->
      {key, order |> Map.fetch!(key) |> Decimal.normalize() |> Decimal.to_string(:normal)}
    end)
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
    assert saved_lines(order) == [@product_line, @shipping_line]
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

  describe "a line sold from the catalogue" do
    test "cannot be renamed, so it cannot become another item", %{conn: conn, user: user} do
      order = order_with(user, [@product_line])
      view = edit(conn, order)

      assert has_element?(view, "input[name='line_item_0_name'][readonly]")

      type_into(view, 0, "name", "Bowl")
      render_hook(view, "save", %{"order" => %{}})

      assert saved_lines(order) == [@product_line]
    end

    test "a line without a catalogue item can still be renamed", %{conn: conn, user: user} do
      plain = Map.delete(@product_line, "catalogue_item_uuid")
      order = order_with(user, [plain])
      view = edit(conn, order)

      refute has_element?(view, "input[name='line_item_0_name'][readonly]")

      type_into(view, 0, "name", "Bowl")
      render_hook(view, "save", %{"order" => %{}})

      assert [%{"name" => "Bowl", "sku" => "VASE-1"}] = saved_lines(order)
    end
  end

  describe "order totals" do
    # As a storefront checkout stores them: the subtotal is the goods, shipping
    # is added on top and not taxed, and the discount is shared between taxed
    # and untaxed goods. 20.00 of the 30.00 is taxed, so 2.00 of the 3.00
    # discount comes off the taxed part: 18.00 at 20% is 3.60.
    @taxed %{@product_line | "taxable" => true}
    @untaxed %{
      "name" => "E-book",
      "description" => "",
      "quantity" => 1,
      "unit_price" => "10.00",
      "total" => "10.00",
      "type" => "product",
      "taxable" => false
    }
    @courier %{@shipping_line | "unit_price" => "5.00", "total" => "5.00"}

    setup %{user: user} do
      # Today's settings differ from the rate the order was placed at.
      Settings.update_setting("billing_tax_enabled", "true")
      Settings.update_setting("billing_default_tax_rate", "9")

      order =
        order_with(user, [@taxed, @untaxed, @courier], %{
          "subtotal" => "30.00",
          "discount_amount" => "3.00",
          "tax_rate" => "0.20",
          # A cent off what a recompute gives: kept totals are visibly kept.
          "tax_amount" => "3.59",
          "total" => "35.59"
        })

      %{order: order}
    end

    @stored %{
      subtotal: "30",
      discount_amount: "3",
      tax_rate: "0.2",
      tax_amount: "3.59",
      total: "35.59"
    }

    test "stay as stored when no line changed", %{conn: conn, order: order} do
      view = edit(conn, order)

      # Leaving inputs without changing them, and a blank added row, change nothing.
      type_into(view, 0, "qty", "2")
      type_into(view, 0, "price", "10,00")
      render_click(view, "add_line_item")
      render_hook(view, "save", %{"order" => %{"notes" => "call first"}})

      assert totals(order) == @stored
      assert saved_lines(order) == [@taxed, @untaxed, @courier]
    end

    test "cannot be set by the client", %{conn: conn, order: order} do
      view = edit(conn, order)

      forged = %{
        "total" => "1",
        "subtotal" => "1",
        "tax_amount" => "0",
        "tax_rate" => "0",
        "line_items" => []
      }

      render_hook(view, "save", %{"order" => forged})

      assert totals(order) == @stored
      assert saved_lines(order) == [@taxed, @untaxed, @courier]
    end

    # Goods 40.00, 30.00 of it taxed; 2.25 of the discount comes off the taxed
    # part: 27.75 at 20% is 5.55. Total 40.00 - 3.00 + 5.00 + 5.55.
    test "follow the order's discount, tax rate and taxable lines on a change", %{
      conn: conn,
      order: order
    } do
      view = edit(conn, order)

      type_into(view, 0, "qty", "3")
      render_hook(view, "save", %{"order" => %{}})

      assert totals(order) == %{
               subtotal: "40",
               discount_amount: "3",
               tax_rate: "0.2",
               tax_amount: "5.55",
               total: "47.55"
             }
    end

    # 1.00 of goods, 3.00 of discount, 5.00 of shipping: the discount takes the
    # goods and 2.00 more, as the storefront works it out. No tax is left.
    test "a discount larger than the goods is kept, and the figures add up", %{
      conn: conn,
      order: order
    } do
      view = edit(conn, order)

      render_click(view, "remove_line_item", %{"id" => "0"})
      type_into(view, 1, "price", "1")
      render_hook(view, "save", %{"order" => %{}})

      assert totals(order) == %{
               subtotal: "1",
               discount_amount: "3",
               tax_rate: "0.2",
               tax_amount: "0",
               total: "3"
             }
    end

    test "a total that would be below zero is refused with a reason", %{conn: conn, order: order} do
      view = edit(conn, order)

      render_click(view, "remove_line_item", %{"id" => "0"})
      render_click(view, "remove_line_item", %{"id" => "2"})
      type_into(view, 1, "price", "1")
      html = render_hook(view, "save", %{"order" => %{}})

      assert html =~ "The total would be below zero"
      assert totals(order) == @stored
    end

    test "of a new order take the tax rate of the profile's country", %{conn: conn, user: user} do
      {:ok, _profile} =
        Billing.create_billing_profile(user, %{
          "type" => "individual",
          "first_name" => "Ada",
          "last_name" => "Lovelace",
          "country" => "EE"
        })

      {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")

      view
      |> element("select[name='user_uuid']")
      |> render_change(%{"user_uuid" => user.uuid})

      type_into(view, 0, "name", "Item")
      type_into(view, 0, "price", "100")
      render_hook(view, "save", %{"order" => %{"currency" => "EUR"}})

      assert [created] =
               user.uuid
               |> Billing.list_user_orders()
               |> Enum.filter(&Decimal.equal?(&1.subtotal, 100))

      assert totals(created) == %{
               subtotal: "100",
               discount_amount: "0",
               tax_rate: "0.24",
               tax_amount: "24",
               total: "124"
             }
    end

    test "a plain order keeps its discount", %{conn: conn, user: user} do
      line = %{"name" => "Item", "quantity" => 2, "unit_price" => "10.00", "total" => "20.00"}

      order =
        order_with(user, [line], %{
          "subtotal" => "20.00",
          "discount_amount" => "2.00",
          "total" => "18.00"
        })

      view = edit(conn, order)
      render_hook(view, "save", %{"order" => %{"notes" => "call first"}})

      assert %{subtotal: "20", total: "18"} = totals(order)

      view = edit(conn, order)
      type_into(view, 0, "qty", "3")
      render_hook(view, "save", %{"order" => %{}})

      assert %{subtotal: "30", discount_amount: "2", total: "28"} = totals(order)
    end
  end

  describe "amounts stored as numbers" do
    @numeric %{"name" => "Item", "quantity" => 1.5, "unit_price" => 99, "total" => 148.5}

    test "are kept by a save that changes no line", %{conn: conn, user: user} do
      order = order_with(user, [@numeric])
      view = edit(conn, order)

      render_hook(view, "save", %{"order" => %{"notes" => "call first"}})

      assert saved_lines(order) == [@numeric]
    end

    test "are not read as nothing when the line changes", %{conn: conn, user: user} do
      order = order_with(user, [@numeric])
      view = edit(conn, order)

      type_into(view, 0, "desc", "gift")
      render_hook(view, "save", %{"order" => %{}})

      assert [%{"quantity" => 1.5, "unit_price" => "99", "total" => total}] = saved_lines(order)
      assert canonical(total) == "148.5"
    end
  end

  describe "a forged update of a row" do
    for {label, params} <- [
          {"a map value", %{"id" => "0", "field" => "description", "value" => %{"a" => "b"}}},
          {"no value", %{"id" => "0", "field" => "unit_price"}},
          {"a nil value", %{"id" => "0", "field" => "unit_price", "value" => nil}},
          {"a word as the id", %{"id" => "abc", "field" => "description", "value" => "x"}},
          {"no id", %{"field" => "description", "value" => "x"}}
        ] do
      test "with #{label} changes nothing", %{conn: conn, user: user} do
        order = order_with(user, [@product_line])
        view = edit(conn, order)

        render_hook(view, "update_line_item", unquote(Macro.escape(params)))
        render_hook(view, "save", %{"order" => %{}})

        assert saved_lines(order) == [@product_line]
      end
    end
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

    test "an unchanged price leaves price on request in place", %{conn: conn, user: user} do
      on_request = %{@product_line | "unit_price" => "0", "total" => "0"}
      on_request = %{on_request | "price_on_request" => true}
      order = order_with(user, [on_request])
      view = edit(conn, order)

      type_into(view, 0, "qty", "3")
      render_hook(view, "save", %{"order" => %{}})

      assert [%{"price_on_request" => true, "quantity" => 3}] = saved_lines(order)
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
