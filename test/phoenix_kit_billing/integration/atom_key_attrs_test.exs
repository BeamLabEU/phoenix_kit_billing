defmodule PhoenixKitBilling.Integration.AtomKeyAttrsTest do
  @moduledoc """
  The create functions take the atom-keyed attrs their docs and the README show.
  They add a string-keyed `"user_uuid"`, which on atom-keyed attrs made a
  mixed-key map that `Ecto.Changeset.cast/3` refuses with a raise.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{BillingProfile, Currency, Order}

  setup do
    Repo.delete_all(Currency)

    {:ok, _eur} =
      Billing.create_currency(%{
        code: "EUR",
        name: "Euro",
        symbol: "€",
        is_default: true,
        exchange_rate: "1.0"
      })

    %{user: fixture_user()}
  end

  test "create_billing_profile/2 takes atom keys", %{user: user} do
    assert {:ok, %BillingProfile{first_name: "John"}} =
             Billing.create_billing_profile(user, %{
               type: "individual",
               first_name: "John",
               last_name: "Doe",
               country: "EE"
             })
  end

  test "create_order/2 takes the README's atom-keyed example", %{user: user} do
    {:ok, profile} =
      Billing.create_billing_profile(user, %{type: "individual", first_name: "J", last_name: "D"})

    assert {:ok, %Order{currency: "EUR"} = order} =
             Billing.create_order(user, %{
               billing_profile_uuid: profile.uuid,
               line_items: [
                 %{name: "Widget", quantity: 1, unit_price: "29.99", total: "29.99"}
               ],
               total: Decimal.new("29.99"),
               currency: "EUR"
             })

    assert Billing.get_order!(order.uuid).billing_snapshot["first_name"] == "J"
  end

  test "create_order/1 takes atom keys, the user among them", %{user: user} do
    assert {:ok, %Order{} = order} =
             Billing.create_order(%{
               user_uuid: user.uuid,
               line_items: [%{name: "Widget", quantity: 1, unit_price: "5.00", total: "5.00"}],
               total: Decimal.new("5.00"),
               billing_snapshot: %{"email" => "a@example.com"}
             })

    assert order.user_uuid == user.uuid
    assert order.currency == "EUR"
  end
end
