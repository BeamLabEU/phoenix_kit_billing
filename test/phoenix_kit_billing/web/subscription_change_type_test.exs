defmodule PhoenixKitBilling.Web.SubscriptionChangeTypeTest do
  @moduledoc """
  Changing a subscription's plan from its page: the confirm button is enabled
  only by the event of the plan select, so the select has to be able to send it.
  """

  use PhoenixKitBilling.LiveCase

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Subscription
  alias PhoenixKitBilling.Test.Repo

  @select ~s(select[name="subscription_type_uuid"])
  @confirm ~s(button[phx-click="change_subscription_type"])

  # A trial, so that signing up charges nothing and needs no payment method.
  defp plan(name, price) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: name,
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new(price),
        currency: "EUR",
        trial_days: 14
      })

    type
  end

  setup %{conn: conn} do
    user = fixture_user()
    current = plan("Current", "5.00")
    other = plan("Other", "7.00")
    chosen = plan("Chosen", "9.00")

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: current.uuid})

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

    view
    |> element(~s(button[phx-click="open_change_subscription_type_modal"]))
    |> render_click()

    %{view: view, subscription: subscription, other: other, chosen: chosen}
  end

  # The browser client throws "form events require the input to be inside a
  # form" for a phx-change field with no form, and sends nothing. LiveViewTest
  # delivers the event anyway, so the markup is what has to be checked.
  test "the plan select sits in a form", %{view: view} do
    doc = view |> render() |> LazyHTML.from_fragment()
    fields = LazyHTML.query(doc, ":is(input, select, textarea)[phx-change]")
    in_forms = LazyHTML.query(doc, "form :is(input, select, textarea)[phx-change]")

    assert LazyHTML.attribute(in_forms, "name") == LazyHTML.attribute(fields, "name")
    assert has_element?(view, "form#change-subscription-type-form #{@select}")
  end

  test "the chosen plan, and no other, is what the subscription changes to", %{
    view: view,
    subscription: subscription,
    other: other,
    chosen: chosen
  } do
    assert has_element?(view, @confirm <> "[disabled]")
    assert has_element?(view, ~s(#{@select} option[value="#{other.uuid}"]))

    view
    |> element(@select)
    |> render_change(%{"subscription_type_uuid" => chosen.uuid})

    refute has_element?(view, @confirm <> "[disabled]")

    view |> element(@confirm) |> render_click()

    changed = Repo.get!(Subscription, subscription.uuid)
    assert changed.subscription_type_uuid == chosen.uuid
    assert Decimal.equal?(changed.price, chosen.price)
  end
end
