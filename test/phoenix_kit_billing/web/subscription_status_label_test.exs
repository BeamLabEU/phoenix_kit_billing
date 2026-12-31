defmodule PhoenixKitBilling.Web.SubscriptionStatusLabelTest do
  @moduledoc """
  Core's `status_badge` derives an English label from the stored status when it is
  given none, so the subscription pages hand it one in the reader's language.
  """

  use PhoenixKitBilling.LiveCase

  import PhoenixKitBilling.Web.Components.SubscriptionHelpers, only: [status_label: 1]

  alias PhoenixKitBilling, as: Billing

  @statuses ~w(trialing active past_due paused cancelled)

  test "every status has a name in the languages the package is translated to" do
    for locale <- ~w(et ru uk de fr), status <- @statuses do
      english =
        Gettext.with_locale(PhoenixKitBilling.Gettext, "en", fn -> status_label(status) end)

      named =
        Gettext.with_locale(PhoenixKitBilling.Gettext, locale, fn -> status_label(status) end)

      assert named != "" and named != english, "#{status} is not translated in #{locale}"
    end
  end

  test "an unknown status is shown readably" do
    assert status_label("on_hold") == "On hold"
  end

  test "the list and the detail page show the label, not the stored value", %{conn: conn} do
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

    subscription
    |> Ecto.Changeset.change(status: "past_due")
    |> PhoenixKitBilling.Test.Repo.update!()

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))

    for path <- ["", "/#{subscription.uuid}"] do
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions#{path}")
      assert has_element?(view, "span.badge", "Past due")
      refute has_element?(view, "span.badge", "past_due")
    end
  end
end
