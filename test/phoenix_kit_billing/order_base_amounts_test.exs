defmodule PhoenixKitBilling.OrderBaseAmountsTest do
  @moduledoc """
  An order keeps the figures it was priced with: the shop's base currency, the rate
  to the order's currency and the total in the base. An update of the amount or the
  currency must not leave them describing the old one. Today's rate is never used.
  """

  use PhoenixKitBilling.DataCase, async: false

  import Ecto.Query

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Order

  # Priced in USD at 1.25 to a EUR base: 25.00 USD is 20.00 EUR.
  defp order(attrs \\ %{}) do
    {:ok, order} =
      Billing.create_order(
        fixture_user(),
        Map.merge(
          %{
            "total" => "25.00",
            "currency" => "USD",
            "base_currency" => "EUR",
            "exchange_rate" => "1.25",
            "base_total" => "20.00",
            "billing_snapshot" => %{"email" => "g@example.com"},
            "line_items" => [%{"name" => "Item", "total" => "25.00"}]
          },
          attrs
        )
      )

    order
  end

  defp edit_order(order, attrs) do
    {:ok, _} = Billing.update_order(order, attrs)
    Billing.get_order!(order.uuid)
  end

  defp figures(order) do
    Enum.map([order.base_currency, order.exchange_rate, order.base_total], fn
      %Decimal{} = number -> number |> Decimal.normalize() |> Decimal.to_string(:normal)
      other -> other
    end)
  end

  test "another currency leaves the rate and the base total unknown" do
    assert figures(edit_order(order(), %{"currency" => "GBP"})) == ["EUR", nil, nil]
  end

  test "the base currency takes the rate one and the total" do
    assert figures(edit_order(order(), %{"currency" => "EUR"})) == ["EUR", "1", "25"]
  end

  test "the base currency in lowercase is still the base" do
    assert figures(edit_order(order(), %{"currency" => "eur"})) == ["EUR", "1", "25"]
  end

  test "the same currency written in another case is not another one" do
    assert figures(edit_order(order(), %{"currency" => "usd"})) == ["EUR", "1.25", "20"]

    updated = edit_order(order(), %{"currency" => "usd", "total" => "10.00"})
    assert figures(updated) == ["EUR", "1.25", "8"]
  end

  test "a new total is converted at the order's own rate" do
    assert figures(edit_order(order(), %{"total" => "10.00"})) == ["EUR", "1.25", "8"]
    assert figures(edit_order(order(), %{"total" => "12.34"})) == ["EUR", "1.25", "9.87"]
  end

  test "a new total of an order in the base currency is the base total" do
    order = order(%{"currency" => "EUR", "exchange_rate" => "1", "base_total" => "25.00"})

    assert figures(edit_order(order, %{"total" => "30.00"})) == ["EUR", "1", "30"]
  end

  test "a new total of an order with no rate leaves no base total" do
    order = order(%{"exchange_rate" => nil, "base_total" => "20.00"})

    assert figures(edit_order(order, %{"total" => "10.00"})) == ["EUR", nil, nil]
  end

  test "figures the caller gives are taken as they are" do
    updated =
      edit_order(order(), %{
        "currency" => "GBP",
        "exchange_rate" => "0.8",
        "base_total" => "31.25"
      })

    assert figures(updated) == ["EUR", "0.8", "31.25"]
  end

  test "an edit of neither amount nor currency keeps them" do
    updated = edit_order(order(), %{"notes" => "a note", "total" => "25", "currency" => "USD"})

    assert figures(updated) == ["EUR", "1.25", "20"]
  end

  # Older orders can have a rate a migration filled in, and no base total on purpose.
  test "a new total leaves an unknown base total unknown" do
    order = order(%{"base_total" => nil})

    assert figures(edit_order(order, %{"total" => "10.00"})) == ["EUR", "1.25", nil]
  end

  test "an unknown base total is known once the order is in the base currency" do
    order = order(%{"currency" => "EUR", "exchange_rate" => "1", "base_total" => nil})

    assert figures(edit_order(order, %{"total" => "30.00"})) == ["EUR", "1", "30"]
  end

  # One of the three alone is already the caller's own word.
  test "each figure the caller gives keeps the others as they were" do
    for {name, value, expected} <- [
          {"base_currency", "GBP", ["GBP", "1.25", "20"]},
          {"exchange_rate", "0.8", ["EUR", "0.8", "20"]},
          {"base_total", "31.25", ["EUR", "1.25", "31.25"]}
        ] do
      updated = edit_order(order(), %{"currency" => "GBP", name => value})

      assert figures(updated) == expected, name
    end
  end

  test "a new total of an order with a rate of zero leaves no base total" do
    order = order()

    {1, _} =
      Order
      |> where([o], o.uuid == ^order.uuid)
      |> Repo.update_all(set: [exchange_rate: Decimal.new(0)])

    updated = edit_order(Billing.get_order!(order.uuid), %{"total" => "10.00"})

    assert figures(updated) == ["EUR", "0", nil]
  end

  test "the base total is rounded to the base currency's own decimals" do
    {:ok, _} =
      Billing.create_currency(%{code: "JPY", name: "Yen", symbol: "¥", decimal_places: 0})

    order =
      order(%{"base_currency" => "JPY", "exchange_rate" => "0.0068", "base_total" => "3676"})

    assert figures(edit_order(order, %{"total" => "10.00"})) == ["JPY", "0.0068", "1471"]
  end

  test "a base total too large for its column is left unknown" do
    order = order(%{"exchange_rate" => "0.000001"})

    assert figures(edit_order(order, %{"total" => "100000000"})) == ["EUR", "0.000001", nil]
  end

  test "an order with no base currency gets none" do
    order = order(%{"base_currency" => nil, "exchange_rate" => nil, "base_total" => nil})

    assert figures(edit_order(order, %{"currency" => "EUR", "total" => "10.00"})) == [
             nil,
             nil,
             nil
           ]
  end
end
