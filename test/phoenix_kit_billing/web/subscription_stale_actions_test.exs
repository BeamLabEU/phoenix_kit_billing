defmodule PhoenixKitBilling.Web.SubscriptionStaleActionsTest do
  @moduledoc """
  Extend and Cancel on a subscription that moved on while the page was open: a
  renewal, another admin. Nothing is written over what the person did not see, and
  the period never ends sooner than it did.
  """

  use PhoenixKitBilling.LiveCase

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Subscription
  alias PhoenixKitBilling.Test.Repo

  @changed "The subscription has changed"
  @ends ~U[2031-03-10 00:00:00Z]
  # The plan is monthly: what one Extend adds.
  @extension 30
  @extend ~s(button[phx-click="extend_subscription"])

  setup %{conn: conn} do
    user = fixture_user()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR",
        trial_days: 14
      })

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid})

    subscription =
      change!(subscription,
        status: "active",
        current_period_start: DateTime.add(@ends, -28, :day),
        current_period_end: @ends
      )

    %{conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid)), subscription: subscription}
  end

  defp change!(subscription, fields) do
    subscription.uuid
    |> then(&Repo.get!(Subscription, &1))
    |> Ecto.Changeset.change(Map.new(fields))
    |> Repo.update!()
  end

  # What a paid renewal does to the row.
  defp renew!(subscription) do
    change!(subscription,
      current_period_start: @ends,
      current_period_end: DateTime.add(@ends, 31, :day)
    )
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions" <> path)
    view
  end

  defp edit_page(conn, subscription), do: open(conn, "/#{subscription.uuid}/edit")

  defp extend(view), do: view |> element(@extend) |> render_click()

  describe "Extend" do
    test "adds one period to the end shown", %{conn: conn, subscription: subscription} do
      conn |> edit_page(subscription) |> extend()

      assert stored(subscription).current_period_end == DateTime.add(@ends, @extension, :day)
    end

    test "adds a second period from the same page", %{conn: conn, subscription: subscription} do
      view = edit_page(conn, subscription)
      extend(view)
      html = extend(view)

      refute html =~ @changed
      assert stored(subscription).current_period_end == DateTime.add(@ends, 2 * @extension, :day)
    end

    test "writes nothing after a renewal, and then extends from the new end",
         %{conn: conn, subscription: subscription} do
      view = edit_page(conn, subscription)
      renewed = renew!(subscription)

      assert extend(view) =~ @changed
      assert stored(subscription).current_period_end == renewed.current_period_end

      refute extend(view) =~ @changed

      assert stored(subscription).current_period_end ==
               DateTime.add(renewed.current_period_end, @extension, :day)
    end

    test "writes nothing after a status change", %{conn: conn, subscription: subscription} do
      view = edit_page(conn, subscription)
      change!(subscription, status: "cancelled")

      assert extend(view) =~ @changed
      assert stored(subscription).current_period_end == @ends
    end

    test "in a second window writes nothing over the first",
         %{conn: conn, subscription: subscription} do
      first = edit_page(conn, subscription)
      second = edit_page(conn, subscription)

      extend(first)

      assert extend(second) =~ @changed
      assert stored(subscription).current_period_end == DateTime.add(@ends, @extension, :day)
    end
  end

  # The edit page's Save writes what its selects show: after another action they must
  # show the plan stored now, or Save would put the old one back.
  describe "Save after another action, with the plan changed meanwhile" do
    setup %{conn: conn, subscription: subscription} do
      view = edit_page(conn, subscription)

      {:ok, other} =
        Billing.create_subscription_type(%{
          name: "Other",
          slug: "other-#{System.unique_integer([:positive])}",
          price: Decimal.new("9.00"),
          currency: "EUR",
          trial_days: 14
        })

      change!(subscription, subscription_type_uuid: other.uuid, price: other.price)

      %{view: view, other: other}
    end

    for event <- ["extend_subscription", "pause_subscription"] do
      test "#{event} leaves the new plan", %{view: view, subscription: subscription, other: other} do
        render_hook(view, unquote(event), %{})
        render_hook(view, "save", %{})

        assert stored(subscription).subscription_type_uuid == other.uuid
      end
    end

    test "a refused Extend leaves the new plan",
         %{view: view, subscription: subscription, other: other} do
      renew!(subscription)

      assert extend(view) =~ @changed
      render_hook(view, "save", %{})

      assert stored(subscription).subscription_type_uuid == other.uuid
    end
  end

  # Where each page's Cancel is, with whether it cancels at once.
  @cancels [
    {"the edit page's Cancel", :edit, "cancel_subscription", false},
    {"the list's Cancel", :list, "cancel_subscription", false},
    {"Cancel at period end", :detail, "cancel_at_period_end", false},
    {"Cancel now", :detail, "cancel_now", true}
  ]

  for {name, page, event, immediately} <- @cancels do
    describe name do
      setup %{conn: conn, subscription: subscription} do
        view =
          case unquote(page) do
            :edit -> edit_page(conn, subscription)
            :list -> open(conn, "")
            :detail -> open(conn, "/#{subscription.uuid}")
          end

        params = if unquote(page) == :list, do: %{"uuid" => subscription.uuid}, else: %{}

        %{press: fn -> render_hook(view, unquote(event), params) end}
      end

      test "cancels what is shown", %{press: press, subscription: subscription} do
        refute press.() =~ @changed

        stored = stored(subscription)

        if unquote(immediately),
          do: assert(stored.status == "cancelled"),
          else: assert(stored.cancel_at_period_end)
      end

      test "writes nothing after a renewal, and cancels on the next press",
           %{press: press, subscription: subscription} do
        renew!(subscription)

        assert press.() =~ @changed
        assert %{status: "active", cancel_at_period_end: false} = stored(subscription)

        refute press.() =~ @changed
        stored = stored(subscription)
        assert stored.status == "cancelled" or stored.cancel_at_period_end
      end
    end
  end
end
