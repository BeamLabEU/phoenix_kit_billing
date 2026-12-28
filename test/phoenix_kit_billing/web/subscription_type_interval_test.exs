defmodule PhoenixKitBilling.Web.SubscriptionTypeIntervalTest do
  @moduledoc """
  A subscription stores its price but not its billing interval, which is read from
  its type: editing the interval of a type in use made every subscriber's price buy
  another length of time.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Subscription, SubscriptionType}
  alias PhoenixKitBilling.Test.Repo

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  defp type! do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    type
  end

  # A trial, so that signing up charges nothing and needs no payment method.
  defp subscriber!(type, change \\ []) do
    {:ok, subscription} =
      Billing.create_subscription(fixture_user().uuid, %{
        subscription_type_uuid: type.uuid,
        trial_days: 14
      })

    subscription |> Ecto.Changeset.change(change) |> Repo.update!()
  end

  defp stored(type), do: Repo.get!(SubscriptionType, type.uuid)

  describe "update_subscription_type/2 on a type in use" do
    for {what, change} <- [
          {"a trialing", []},
          {"an active", [status: "active"]},
          {"a paused", [status: "paused"]},
          {"a past due", [status: "past_due"]},
          {"a cancelling", [status: "active", cancel_at_period_end: true]}
        ] do
      test "keeps its interval while #{what} subscription is on it" do
        type = type!()
        subscriber!(type, unquote(change))

        for attrs <- [%{interval: "year"}, %{interval_count: 3}] do
          assert {:error, changeset} = Billing.update_subscription_type(type, attrs)
          assert changeset.action == :update
          [{field, {message, _}}] = changeset.errors
          assert field == hd(Map.keys(attrs))
          assert message =~ "Create a new subscription type"
        end

        assert %{interval: "month", interval_count: 1} = stored(type)
      end
    end

    test "saves its other fields, with the interval sent back as it is" do
      type = type!()
      subscriber!(type)

      assert {:ok, _} =
               Billing.update_subscription_type(type, %{
                 "name" => "Renamed",
                 "price" => "7.00",
                 "interval" => "month",
                 "interval_count" => "1",
                 "active" => "false"
               })

      assert %{name: "Renamed", active: false, interval: "month"} = stored(type)
      assert Decimal.equal?(stored(type).price, "7.00")
    end

    test "can change it once every subscription is cancelled" do
      type = type!()
      subscriber!(type, status: "cancelled")

      assert {:ok, _} = Billing.update_subscription_type(type, %{interval: "year"})
      assert stored(type).interval == "year"
    end

    test "can change it while nobody is on it" do
      assert {:ok, _} = Billing.update_subscription_type(type!(), %{interval: "year"})
    end
  end

  # A subscription made at the same moment waits for the edit, or the edit for it:
  # both take the type's row.
  describe "the type's row lock" do
    defp locks(fun) do
      test_pid = self()
      ref = make_ref()

      :telemetry.attach(
        ref,
        [:phoenix_kit_billing, :test, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if query =~ "phoenix_kit_subscription_types" and query =~ ~r/FOR (SHARE|UPDATE)/,
            do: send(test_pid, {ref, Regex.run(~r/FOR (SHARE|UPDATE)/, query) |> hd()})
        end,
        nil
      )

      fun.()
      :telemetry.detach(ref)

      receive do
        {^ref, lock} -> lock
      after
        0 -> nil
      end
    end

    test "is taken by an edit, a sign-up and a plan change" do
      type = type!()
      other = type!()

      assert locks(fn -> Billing.update_subscription_type(type, %{name: "N"}) end) ==
               "FOR UPDATE"

      assert locks(fn -> subscriber!(type) end) == "FOR SHARE"

      subscription = Repo.get_by!(Subscription, subscription_type_uuid: type.uuid)

      assert locks(fn -> Billing.change_subscription_type(subscription, other.uuid) end) ==
               "FOR SHARE"
    end
  end

  test "the form says so at the field, and keeps the rest", %{conn: conn} do
    type = type!()
    subscriber!(type)

    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")

    html =
      view
      |> form("form[phx-submit=save]", %{
        "subscription_type" => %{"name" => "Renamed", "interval" => "year"}
      })
      |> render_submit()

    assert html =~ "Create a new subscription type"
    assert has_element?(view, ~s(select[name="subscription_type[interval]"]))
    assert has_element?(view, ~s(input[name="subscription_type[name]"][value="Renamed"]))
    assert %{name: "Plan", interval: "month"} = stored(type)
  end
end
