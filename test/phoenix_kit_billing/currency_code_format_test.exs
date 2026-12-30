defmodule PhoenixKitBilling.CurrencyCodeFormatTest do
  @moduledoc """
  The context takes any currency code of three letters, enabled here or not, and
  checks it only when it changes: a stored code is never rewritten.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Order, SubscriptionType}

  defp create_order(currency) do
    Billing.create_order(fixture_user(), %{
      "total" => "10.00",
      "currency" => currency,
      "billing_snapshot" => %{"email" => "g@example.com"},
      "line_items" => [%{"name" => "Item", "total" => "10.00"}]
    })
  end

  defp create_type(currency) do
    Billing.create_subscription_type(%{
      name: "Plan",
      slug: "plan-#{System.unique_integer([:positive])}",
      price: "10.00",
      currency: currency
    })
  end

  defp store(schema, uuid, currency) do
    schema
    |> where([r], r.uuid == ^uuid)
    |> Repo.update_all(set: [currency: currency])
  end

  test "an order is not created or moved to a code that is not three letters" do
    for code <- ["zz!", "12€", "E R"] do
      assert {:error, changeset} = create_order(code)
      assert %{currency: [_]} = errors_on(changeset)
    end

    {:ok, order} = create_order("EUR")
    assert {:error, changeset} = Billing.update_order(order, %{"currency" => "zz!"})
    assert %{currency: [_]} = errors_on(changeset)
  end

  test "an order takes a code that no currency here has, in either case" do
    for code <- ["XTS", "eur"] do
      assert {:ok, %{currency: ^code}} = create_order(code)
    end
  end

  test "an order stored with another code keeps it through an edit" do
    {:ok, order} = create_order("EUR")
    store(Order, order.uuid, "E1R")

    assert {:ok, %{currency: "E1R"}} =
             order.uuid |> Billing.get_order!() |> Billing.update_order(%{"notes" => "a note"})
  end

  defp add_currency(code),
    do: Billing.create_currency(%{code: code, name: "Name", symbol: "¤"})

  # An order in it would be refused, so it is not added either.
  test "a currency is not added under a code that is not three letters" do
    for code <- ["P2P", "12€"] do
      assert {:error, changeset} = add_currency(code)
      assert %{code: [_]} = errors_on(changeset)
    end

    assert {:ok, %{code: "XTS"}} = add_currency("xts")
  end

  test "a currency stored with another code can still be edited" do
    {:ok, currency} = add_currency("XTS")

    Currency
    |> where([c], c.uuid == ^currency.uuid)
    |> Repo.update_all(set: [code: "P2P"])

    stored = Repo.get!(Currency, currency.uuid)

    assert {:ok, %{code: "P2P", enabled: false}} =
             Billing.update_currency(stored, %{enabled: false})
  end

  test "a subscription type is checked the same way" do
    assert {:error, changeset} = create_type("zz!")
    assert %{currency: [_]} = errors_on(changeset)

    {:ok, type} = create_type("xts")
    assert type.currency == "xts"

    store(SubscriptionType, type.uuid, "E1R")
    {:ok, stored} = Billing.get_subscription_type(type.uuid)

    assert {:ok, %{currency: "E1R"}} =
             Billing.update_subscription_type(stored, %{name: "Renamed"})
  end
end
