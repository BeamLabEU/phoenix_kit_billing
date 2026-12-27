defmodule PhoenixKitBilling.Web.AdminPagesReviewFixesTest do
  @moduledoc """
  Admin and customer pages: a filter that matches nothing can still be cleared,
  the subscriptions cards count every subscription, a plan with paused
  subscriptions is not deleted, the billing profile form takes the customer the
  order form names, the customer pages send a visitor to the real log-in path,
  and the subscription form says what its buttons do.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.SubscriptionType
  alias PhoenixKitBilling.Test.Repo

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()
    {:ok, conn: put_test_scope(conn, fake_scope()), user: user}
  end

  defp plan(attrs \\ %{}) do
    {:ok, type} =
      %{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      }
      |> Map.merge(attrs)
      |> Billing.create_subscription_type()

    type
  end

  defp trialing(user, type) do
    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid, trial_days: 14})

    subscription
  end

  describe "a search that matches nothing" do
    test "orders: the empty state can clear it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/orders?search=no-such-order")

      assert has_element?(view, "#orders-empty-clear-filters")
    end

    test "orders trash: says nothing matched, not that the trash is empty", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/orders?trash=1&search=nothing")

      assert has_element?(view, "#orders-trash-no-match #orders-empty-clear-filters")
      refute has_element?(view, "#orders-trash-empty")
    end

    test "invoices, transactions and profiles: the empty state can clear it", %{conn: conn} do
      for {path, id} <- [
            {"/en/admin/billing/invoices?search=zz", "#invoices-empty-clear-filters"},
            {"/en/admin/billing/transactions?search=zz", "#transactions-empty-clear-filters"},
            {"/en/admin/billing/profiles?search=zz", "#billing-profiles-empty-clear-filters"}
          ] do
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, id), path
      end
    end

    test "subscriptions: the empty state can clear it", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions?search=zz")

      assert has_element?(view, "#subscriptions-empty-clear-filters")
    end

    test "with no filter, no clear button is shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/orders")

      refute has_element?(view, "#orders-empty-clear-filters")
    end
  end

  test "the subscriptions cards count every subscription, whatever the filter", %{
    conn: conn,
    user: user
  } do
    type = plan()
    trialing(user, type)
    trialing(fixture_user(), type)

    {:ok, _view, html} = live(conn, "/en/admin/billing/subscriptions?status=active")

    # Two trialing subscriptions, none active: the total card reads 2.
    assert html =~ ~r/>Total<\/div>\s*<div class="stat-value text-2xl">\s*2\s*</
  end

  test "a plan with a paused subscription is not deleted", %{conn: conn, user: user} do
    type = plan()
    {:ok, _paused} = user |> trialing(type) |> Billing.pause_subscription()

    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types")

    html = render_click(view, "delete_subscription_type", %{"uuid" => type.uuid})

    assert html =~ "Cannot delete subscription type with active subscriptions"
    assert Repo.get(SubscriptionType, type.uuid)
  end

  test "the new billing profile form selects the customer the link names", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, "/en/admin/billing/profiles/new?user_uuid=#{user.uuid}")

    assert has_element?(view, ~s|select[name="user_uuid"] option[value="#{user.uuid}"][selected]|)
  end

  test "a customer page without a user sends the visitor to the log-in page", %{conn: conn} do
    conn = put_test_scope(conn, %{fake_scope() | user: nil, authenticated?: false})

    assert {:error, {:live_redirect, %{to: to}}} = live(conn, "/en/dashboard/billing-orders")
    assert to =~ "/users/log-in"
    refute to =~ "phoenix_kit/users"
  end

  describe "the subscription form" do
    test "names the extension by the plan's period and the trial cancel by its end", %{
      conn: conn,
      user: user
    } do
      type = plan(%{interval: "year"})
      subscription = trialing(user, type)

      {:ok, _view, html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}/edit")

      assert html =~ "Extend by 365 days"
      assert html =~ "It will end when the trial ends."
      refute html =~ "The trial will end immediately"
    end
  end
end
