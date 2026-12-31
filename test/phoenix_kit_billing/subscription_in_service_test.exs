defmodule PhoenixKitBilling.SubscriptionInServiceTest do
  @moduledoc """
  Whether a customer has the service of a subscription at a moment, and the features
  that gives them.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Subscription

  @ends ~U[2031-03-10 12:00:00Z]
  @before ~U[2031-03-10 11:59:59Z]
  @after_end ~U[2031-03-10 12:00:01Z]

  describe "Subscription.in_service?/2" do
    defp at(moments, fields) do
      subscription = struct!(%Subscription{current_period_end: @ends}, fields)
      Enum.map(moments, &Subscription.in_service?(subscription, &1))
    end

    test "active and trialing: yes, also between the end and the daily run" do
      for status <- ["active", "trialing"] do
        assert at([@before, @ends, @after_end], status: status) == [true, true, true]
      end
    end

    test "active with a period of no length: yes, the run is about to charge it" do
      assert at([@ends, @after_end], status: "active", current_period_start: @ends) ==
               [true, true]
    end

    test "set to cancel at the period's end: until that end, whatever the status" do
      for status <- ["active", "trialing", "past_due"] do
        fields = [
          status: status,
          cancel_at_period_end: true,
          grace_period_end: DateTime.add(@ends, 3, :day)
        ]

        assert at([@before, @ends, @after_end], fields) == [true, false, false]
      end
    end

    test "past due: until the grace period's end" do
      grace_end = DateTime.add(@ends, 3, :day)
      moments = [@after_end, DateTime.add(grace_end, -1), grace_end, DateTime.add(grace_end, 1)]

      assert at(moments, status: "past_due", grace_period_end: grace_end) ==
               [true, true, false, false]
    end

    test "past due: never less than the period paid for" do
      # A renewal is tried up to a day early, and the grace period can be set to 0 days.
      for grace_end <- [nil, DateTime.add(@ends, -20, :hour)] do
        assert at([@before, @ends], status: "past_due", grace_period_end: grace_end) ==
                 [true, false]
      end
    end

    test "paused and cancelled: no, whatever is left of the period" do
      for status <- ["paused", "cancelled"], cancelling <- [true, false] do
        fields = [
          status: status,
          cancel_at_period_end: cancelling,
          grace_period_end: DateTime.add(@ends, 3, :day)
        ]

        assert at([@before, @after_end], fields) == [false, false]
      end
    end

    test "is asked about now by default" do
      running = %Subscription{
        status: "past_due",
        current_period_end: in_hours(-1),
        grace_period_end: in_hours(1)
      }

      assert Subscription.in_service?(running)
      refute Subscription.in_service?(%{running | grace_period_end: in_hours(-1)})
    end

    test "active?/1 still looks at the status only" do
      over = %Subscription{
        status: "past_due",
        current_period_end: in_hours(-72),
        grace_period_end: in_hours(-1)
      }

      assert Subscription.active?(over)
      refute Subscription.in_service?(over)
    end
  end

  describe "user_features/1 and user_has_feature?/2" do
    setup do
      %{user: fixture_user()}
    end

    test "come from the plan of a subscription in service", %{user: user} do
      subscribe!(user, ["api_access", "Priority support"])

      assert Billing.user_features(user.uuid) == ["api_access", "Priority support"]
      assert Billing.user_has_feature?(user.uuid, "api_access")
      assert Billing.user_has_feature?(user.uuid, "Priority support")
      refute Billing.user_has_feature?(user.uuid, "priority support")
      refute Billing.user_has_feature?(user.uuid, "api")
    end

    test "end with the service, not with the status", %{user: user} do
      subscription =
        subscribe!(user, ["api_access"],
          status: "past_due",
          current_period_end: in_hours(-48),
          grace_period_end: in_hours(24)
        )

      assert Billing.user_has_feature?(user.uuid, "api_access")

      change!(subscription, grace_period_end: in_hours(-1))
      refute Billing.user_has_feature?(user.uuid, "api_access")
      assert Billing.user_features(user.uuid) == []
    end

    test "of two subscriptions, only the one in service counts", %{user: user} do
      ended = subscribe!(user, ["reports", "api_access"])
      subscribe!(user, ["api_access", "exports"])
      assert Billing.user_features(user.uuid) == ["reports", "api_access", "exports"]

      for fields <- [
            [status: "cancelled", cancelled_at: in_hours(-1)],
            [status: "paused"],
            [status: "active", cancel_at_period_end: true, current_period_end: in_hours(-1)]
          ] do
        change!(ended, fields)
        assert Billing.user_features(user.uuid) == ["api_access", "exports"]
        refute Billing.user_has_feature?(user.uuid, "reports")
        assert Billing.user_has_feature?(user.uuid, "api_access")
      end
    end

    test "a plan without features gives none", %{user: user} do
      subscribe!(user, [])

      assert Billing.user_features(user.uuid) == []
      refute Billing.user_has_feature?(user.uuid, "api_access")
    end

    test "a plan no longer offered still counts for its subscribers", %{user: user} do
      %{subscription_type_uuid: type_uuid} = subscribe!(user, ["api_access"])
      {:ok, type} = Billing.get_subscription_type(type_uuid)
      {:ok, _} = Billing.update_subscription_type(type, %{active: false})

      assert Billing.user_has_feature?(user.uuid, "api_access")
    end

    test "another user, an unknown one and no user have none", %{user: user} do
      subscribe!(user, ["api_access"])

      for uuid <- [fixture_user().uuid, Ecto.UUID.generate(), "not-a-uuid", "", nil] do
        assert Billing.user_features(uuid) == []
        refute Billing.user_has_feature?(uuid, "api_access")
      end
    end

    test "answer the same while billing is disabled, as the other readers do", %{user: user} do
      subscribe!(user, ["api_access"])
      Settings.update_setting("billing_enabled", "false")
      on_exit(fn -> Settings.update_setting("billing_enabled", "true") end)

      refute Billing.enabled?()
      assert [_] = Billing.list_user_subscriptions(user.uuid)
      assert Billing.user_has_feature?(user.uuid, "api_access")
    end

    test "are read in one query", %{user: user} do
      subscribe!(user, ["reports"])
      subscribe!(user, ["api_access"])
      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler,
        [:phoenix_kit_billing, :test, :repo, :query],
        fn _event, _measurements, _meta, _config ->
          if self() == test_pid, do: send(test_pid, :query)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      assert Billing.user_has_feature?(user.uuid, "api_access")

      assert_received :query
      refute_received :query
    end
  end

  defp in_hours(hours) do
    DateTime.utc_now() |> DateTime.add(hours, :hour) |> DateTime.truncate(:second)
  end

  # A trial, so that no card is asked for, then as `fields` say.
  defp subscribe!(user, features, fields \\ [status: "active"]) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR",
        features: features
      })

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        trial_days: 14
      })

    change!(subscription, fields)
  end

  defp change!(subscription, fields) do
    Subscription
    |> Repo.get!(subscription.uuid)
    |> Ecto.Changeset.change(Map.new(fields))
    |> Repo.update!()
  end
end
