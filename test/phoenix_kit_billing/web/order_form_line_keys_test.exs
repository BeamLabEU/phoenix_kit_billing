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

  test "submitting a focused description preserves the quoted line and order totals", %{
    conn: conn,
    user: user
  } do
    quoted = %{@product_line | "total" => "17.50"}
    order = order_with(user, [quoted], %{"subtotal" => "17.50", "total" => "17.50"})
    view = edit(conn, order)

    view
    |> form("form[phx-submit=save]", %{"line_item_0_desc" => "Gift order"})
    |> render_submit()

    assert saved_lines(order) == [%{quoted | "description" => "Gift order"}]
    assert %{subtotal: "17.5", total: "17.5"} = totals(order)
  end

  test "an invalid price does not overwrite the stored amount", %{conn: conn, user: user} do
    order = order_with(user, [@product_line])
    view = edit(conn, order)

    html =
      view
      |> form("form[phx-submit=save]", %{"line_item_0_price" => "typo"})
      |> render_submit()

    assert html =~ "Enter a positive whole quantity"
    assert saved_lines(order) == [@product_line]

    type_into(view, 0, "price", "10.00")
    type_into(view, 0, "qty", "2x")
    assert render_hook(view, "save", %{"order" => %{}}) =~ "Enter a positive whole quantity"
    assert saved_lines(order) == [@product_line]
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
      render_hook(view, "save", %{"order" => %{"currency" => "EUR", "status" => "paid"}})

      assert [created] =
               user.uuid
               |> Billing.list_user_orders()
               |> Enum.filter(&Decimal.equal?(&1.subtotal, 100))

      assert created.status == "draft"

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

      assert saved_lines(order) == [Map.put(@numeric, "description", "gift")]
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

  describe "the save takes only what the form edits from the client" do
    test "so other order fields cannot be set", %{conn: conn, user: user} do
      order = order_with(user, [@product_line])
      view = edit(conn, order)
      before = Billing.get_order!(order.uuid)

      forged = %{
        "notes" => "call first",
        "metadata" => %{"shipping_pay_on_delivery" => false},
        "order_number" => "FORGED-1",
        "paid_at" => "2026-01-01T00:00:00Z",
        "confirmed_at" => "2026-01-01T00:00:00Z",
        "payment_method" => "paypal",
        "discount_code" => "FREE",
        "base_currency" => "USD",
        "base_total" => "1",
        "exchange_rate" => "2",
        "billing_snapshot" => %{"email" => "forged@example.com"}
      }

      render_hook(view, "save", %{"order" => forged})

      saved = Billing.get_order!(order.uuid)
      assert saved.notes == "call first"

      fields = ~w(order_number paid_at confirmed_at payment_method discount_code
                  base_currency base_total exchange_rate billing_snapshot)a

      assert Map.take(saved, fields) == Map.take(before, fields)
      refute Map.has_key?(saved.metadata, "shipping_pay_on_delivery")
    end
  end

  # The first storefront release stored the tax amount and left the rate at 0.
  describe "an order that stored its tax but not the rate" do
    @goods %{"name" => "Item", "quantity" => 1, "unit_price" => "77.00", "total" => "77.00"}
    @delivery %{@shipping_line | "unit_price" => "3.00", "total" => "3.00"}

    setup %{user: user} do
      # Not the rate the order was placed at, so using it would show.
      Settings.update_setting("billing_tax_enabled", "true")
      Settings.update_setting("billing_default_tax_rate", "9")

      stored = %{
        "subtotal" => "77.00",
        "tax_rate" => "0",
        "tax_amount" => "15.40",
        "total" => "95.40"
      }

      %{stored: stored, order: order_with(user, [@goods, @delivery], stored)}
    end

    test "keeps its totals while the lines do not change", %{conn: conn, order: order} do
      view = edit(conn, order)

      render_hook(view, "save", %{"order" => %{"notes" => "call first"}})

      assert %{tax_rate: "0", tax_amount: "15.4", total: "95.4"} = totals(order)
    end

    # 15.40 on 77.00 is 20%: 154.00 of goods carry 30.80.
    test "is recalculated at the rate its stored amounts show", %{conn: conn, order: order} do
      view = edit(conn, order)

      type_into(view, 0, "qty", "2")
      render_hook(view, "save", %{"order" => %{}})

      assert totals(order) == %{
               subtotal: "154",
               discount_amount: "0",
               tax_rate: "0.2",
               tax_amount: "30.8",
               total: "187.8"
             }
    end

    # An order of that release as it is stored: four goods lines with no
    # `taxable` key, which are taxed, and a shipping line, which is not.
    # 15.40 on 77.00 is 20%; one more of the 9.00 line makes 86.00 and 17.20.
    test "of the first release's shape keeps its shipping and its rate", %{
      conn: conn,
      user: user,
      stored: stored
    } do
      goods =
        for {name, amount} <- [{"A", "59.00"}, {"B", "9.00"}, {"C", "6.00"}, {"D", "3.00"}] do
          %{
            "name" => name,
            "quantity" => 1,
            "unit_price" => amount,
            "total" => amount,
            "type" => "product"
          }
        end

      shipping = %{
        "name" => "Shipping: slow",
        "quantity" => 1,
        "unit_price" => "3.00",
        "total" => "3.00",
        "type" => "shipping"
      }

      order =
        order_with(
          user,
          goods ++ [shipping],
          Map.put(stored, "metadata", %{"source" => "shop_checkout"})
        )

      view = edit(conn, order)

      type_into(view, 1, "qty", "2")
      render_hook(view, "save", %{"order" => %{}})

      assert totals(order) == %{
               subtotal: "86",
               discount_amount: "0",
               tax_rate: "0.2",
               tax_amount: "17.2",
               total: "106.2"
             }

      assert List.last(saved_lines(order)) == shipping
      assert Billing.get_order!(order.uuid).metadata["source"] == "shop_checkout"
    end

    for {label, line, tax} <- [
          {"no taxable goods", %{"taxable" => false}, "15.40"},
          {"less taxable goods than tax", %{}, "100.00"}
        ] do
      test "with #{label} has no rate to read, so a line change is refused", %{
        conn: conn,
        user: user,
        stored: stored
      } do
        lines = [Map.merge(@goods, unquote(Macro.escape(line))), @delivery]
        order = order_with(user, lines, %{stored | "tax_amount" => unquote(tax)})
        before = totals(order)
        view = edit(conn, order)

        type_into(view, 0, "qty", "2")
        html = render_hook(view, "save", %{"order" => %{}})

        assert html =~ "has tax but no usable tax rate"
        assert totals(order) == before
        assert saved_lines(order) == lines
      end
    end
  end

  test "changing the billing profile of a stored order does not change its tax rate", %{
    conn: conn,
    user: user
  } do
    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace",
        "country" => "EE"
      })

    line = %{"name" => "Item", "quantity" => 1, "unit_price" => "100.00", "total" => "100.00"}

    order =
      order_with(user, [line], %{
        "subtotal" => "100.00",
        "tax_rate" => "0.20",
        "tax_amount" => "20.00",
        "total" => "120.00"
      })

    view = edit(conn, order)

    render_hook(view, "select_billing_profile", %{
      "order" => %{"billing_profile_uuid" => profile.uuid}
    })

    type_into(view, 0, "qty", "2")
    render_hook(view, "save", %{"order" => %{}})

    assert Billing.get_order!(order.uuid).billing_profile_uuid == profile.uuid
    assert %{tax_rate: "0.2", tax_amount: "40", total: "240"} = totals(order)
  end

  describe "a forged removal of a row" do
    for {label, params} <- [
          {"a word as the id", %{"id" => "abc"}},
          {"a map as the id", %{"id" => %{"a" => "b"}}},
          {"no id", %{}}
        ] do
      test "with #{label} removes nothing", %{conn: conn, user: user} do
        order = order_with(user, [@product_line, @shipping_line])
        view = edit(conn, order)

        render_hook(view, "remove_line_item", unquote(Macro.escape(params)))
        render_hook(view, "save", %{"order" => %{}})

        assert saved_lines(order) == [@product_line, @shipping_line]
      end
    end
  end

  # None of these is something the form sends, and none may crash the page: an
  # unhandled event kills the LiveView and drops the admin's open form.
  describe "a forged save that is not the form's shape" do
    for {label, params} <- [
          {"no order map", %{}},
          {"a string as the order", %{"order" => "forged"}},
          {"nil as the order", %{"order" => nil}},
          {"a list as the order", %{"order" => ["a"]}}
        ] do
      test "with #{label} saves nothing and keeps the page", %{conn: conn, user: user} do
        order = order_with(user, [@product_line])
        view = edit(conn, order)

        html = render_hook(view, "save", unquote(Macro.escape(params)))

        assert html =~ "Edit Order"
        assert saved_lines(order) == [@product_line]
      end
    end

    test "with a map as a field the form edits ignores the value", %{conn: conn, user: user} do
      order = order_with(user, [@product_line])
      view = edit(conn, order)

      render_hook(view, "save", %{
        "order" => %{
          "currency" => %{"a" => "b"},
          "status" => %{"a" => "b"},
          "notes" => %{"a" => "b"}
        }
      })

      saved = Billing.get_order!(order.uuid)
      assert saved.currency == "EUR"
      assert saved.status == "pending"
      assert saved.notes == nil
      assert saved.line_items == [@product_line]
    end
  end

  describe "a forged select event" do
    test "with a map as the user uuid selects nothing and keeps the page", %{
      conn: conn,
      user: user
    } do
      order = order_with(user, [@product_line])
      view = edit(conn, order)

      html = render_hook(view, "select_user", %{"user_uuid" => %{"a" => "b"}})
      html = render_hook(view, "select_user", %{})

      # The forged value changed nothing: the order's customer stays selected.
      assert html =~ ~s(value="#{user.uuid}" selected)
      render_hook(view, "save", %{"order" => %{}})

      assert Billing.get_order!(order.uuid).user_uuid == user.uuid
    end

    test "with a map as the profile uuid selects nothing and keeps the page", %{
      conn: conn,
      user: user
    } do
      order = order_with(user, [@product_line])
      view = edit(conn, order)

      html = render_hook(view, "select_billing_profile", %{"profile_uuid" => %{"a" => "b"}})

      html =
        render_hook(view, "select_billing_profile", %{
          "order" => %{"billing_profile_uuid" => %{"a" => "b"}}
        })

      render_hook(view, "select_billing_profile", %{})

      assert html =~ "Edit Order"
      assert Billing.get_order!(order.uuid).billing_profile_uuid == nil
    end

    test "with text that is not a uuid selects nothing and keeps the page", %{
      conn: conn,
      user: user
    } do
      order = order_with(user, [@product_line])
      view = edit(conn, order)

      html = render_hook(view, "select_user", %{"user_uuid" => "not-a-uuid"})

      assert html =~ ~s(value="#{user.uuid}" selected)
      render_hook(view, "save", %{"order" => %{}})

      assert Billing.get_order!(order.uuid).user_uuid == user.uuid
    end

    test "with another customer's profile selects nothing", %{conn: conn, user: user} do
      {:ok, own} =
        Billing.create_billing_profile(user, %{
          "type" => "individual",
          "first_name" => "Ada",
          "last_name" => "Lovelace",
          "country" => "EE"
        })

      {:ok, other} =
        Billing.create_billing_profile(fixture_user(), %{
          "type" => "individual",
          "first_name" => "Grace",
          "last_name" => "Hopper",
          "country" => "FI"
        })

      order = order_with(user, [@product_line], %{"billing_profile_uuid" => own.uuid})
      view = edit(conn, order)

      render_hook(view, "select_billing_profile", %{"profile_uuid" => other.uuid})
      render_hook(view, "save", %{"order" => %{}})

      assert Billing.get_order!(order.uuid).billing_profile_uuid == own.uuid
    end
  end
end
