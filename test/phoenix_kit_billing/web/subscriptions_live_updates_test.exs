defmodule PhoenixKitBilling.Web.SubscriptionsLiveUpdatesTest do
  @moduledoc """
  The subscriptions page follows what the daily run does while it is open.
  """

  use PhoenixKitBilling.LiveCase
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Test.Repo
  alias PhoenixKitBilling.Workers.SubscriptionRenewalWorker

  test "a renewal that could not be paid leaves the list of active ones", %{conn: conn} do
    start_supervised!({Oban, repo: Repo, testing: :manual})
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

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(status: "active", current_period_end: ends)
    |> Repo.update!()

    {:ok, view, html} =
      conn
      |> put_test_scope(fake_scope(user_uuid: user.uuid))
      |> live("/en/admin/billing/subscriptions?status=active")

    assert html =~ user.email

    capture_log(fn ->
      perform_job(SubscriptionRenewalWorker, %{subscription_uuid: subscription.uuid})
    end)

    assert Billing.get_subscription(subscription.uuid).status == "past_due"
    refute render(view) =~ user.email
  end
end
