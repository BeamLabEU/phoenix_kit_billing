defmodule PhoenixKitBilling.OrderExpectedCurrencyTest do
  @moduledoc """
  `update_order/3` with `:expected_currency` writes nothing when the stored order
  is in another currency than the caller's amounts were made in.
  """

  use PhoenixKitBilling.DataCase, async: false

  import Ecto.Query

  alias PhoenixKit.Modules.Billing, as: LegacyBilling
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Order

  setup do
    {:ok, order} =
      Billing.create_order(fixture_user(), %{
        "total" => "10.00",
        "currency" => "EUR",
        "billing_snapshot" => %{"email" => "g@example.com"},
        "line_items" => [%{"name" => "Item", "total" => "10.00"}]
      })

    # The struct a caller read before the currency changed.
    {:ok, _} = Billing.update_order(order, %{"currency" => "USD"})
    %{order: order}
  end

  defp stored(order) do
    order = Billing.get_order!(order.uuid)
    {Decimal.to_string(order.total), order.currency}
  end

  test "another currency than the expected one writes nothing", %{order: order} do
    assert Billing.update_order(order, %{"total" => "12.00"}, expected_currency: "EUR") ==
             {:error, :order_currency_changed}

    assert stored(order) == {"10.00", "USD"}
  end

  test "the expected currency, in either case, is written to", %{order: order} do
    assert {:ok, _} = Billing.update_order(order, %{"total" => "12.00"}, expected_currency: "usd")

    assert stored(order) == {"12.00", "USD"}
  end

  test "an order that takes no edit says that first", %{order: order} do
    {:ok, _} = Billing.cancel_order(Billing.get_order!(order.uuid), "changed my mind")

    assert Billing.update_order(order, %{"total" => "12.00"}, expected_currency: "EUR") ==
             {:error, :order_not_editable}
  end

  test "an order in the trash says that first", %{order: order} do
    {:ok, cancelled} = Billing.cancel_order(Billing.get_order!(order.uuid), "changed my mind")
    {:ok, _} = Billing.trash_order(cancelled)

    assert Billing.update_order(order, %{"total" => "12.00"}, expected_currency: "EUR") ==
             {:error, :order_trashed}
  end

  # A code stored before codes were checked, or by an import.
  test "a stored code in lowercase is the expected currency", %{order: order} do
    {1, _} =
      Order
      |> where([o], o.uuid == ^order.uuid)
      |> Repo.update_all(set: [currency: "usd"])

    assert {:ok, _} = Billing.update_order(order, %{"total" => "12.00"}, expected_currency: "USD")
    assert stored(order) == {"12.00", "usd"}
  end

  test "the legacy namespace takes the option too", %{order: order} do
    assert LegacyBilling.update_order(order, %{"total" => "12.00"}, expected_currency: "EUR") ==
             {:error, :order_currency_changed}

    assert stored(order) == {"10.00", "USD"}
  end

  test "without the option nothing is expected", %{order: order} do
    assert {:ok, _} = Billing.update_order(order, %{"total" => "12.00"})

    assert stored(order) == {"12.00", "USD"}
  end
end
