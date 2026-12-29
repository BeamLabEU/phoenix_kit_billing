defmodule PhoenixKitBilling.SubscriptionStaleJobWritesTest do
  @moduledoc """
  A job reads a subscription, asks the provider, and writes afterwards. What an admin
  did meanwhile waits for the charge's lock and lands just before that write, which
  must not undo it: a cancelled subscription put back to past due is charged again by
  dunning.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{PaymentMethod, Subscription}
  alias PhoenixKitBilling.Workers.{SubscriptionCharge, SubscriptionDunningWorker}

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Settings.update_setting("billing_tax_enabled", "false")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    user = fixture_user()

    {:ok, method} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: "stripe",
        provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

    attrs = %{subscription_type_uuid: type.uuid, payment_method_uuid: method.uuid}

    %{user: user, attrs: attrs}
  end

  # What a job holds: the subscription as it read it, `status` and period end.
  defp read!(%{user: user, attrs: attrs}, fields) do
    {:ok, subscription} =
      Billing.create_subscription(user.uuid, Map.put(attrs, :trial_days, 30))

    change!(subscription, Keyword.merge([trial_end: nil], fields))
  end

  defp change!(subscription, fields) do
    Subscription
    |> Repo.get!(subscription.uuid)
    |> Ecto.Changeset.change(Map.new(fields))
    |> Repo.update!()
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp ends(days) do
    DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)
  end

  describe "mark_past_due/1" do
    test "leaves a subscription cancelled meanwhile cancelled, and says so", context do
      read = read!(context, status: "active", current_period_end: ends(0))
      {:ok, _} = Billing.cancel_subscription(read, immediately: true)

      # The line is at :info, under the suite's level.
      Logger.put_module_level(SubscriptionCharge, :info)
      on_exit(fn -> Logger.delete_module_level(SubscriptionCharge) end)
      log = capture_log(fn -> SubscriptionCharge.mark_past_due(read) end)

      assert stored(read).status == "cancelled"
      assert log =~ "not marked past due"
    end

    test "leaves one paused meanwhile paused", context do
      read = read!(context, status: "active", current_period_end: ends(0))
      {:ok, _} = Billing.pause_subscription(read)

      capture_log(fn -> SubscriptionCharge.mark_past_due(read) end)

      assert stored(read).status == "paused"
    end

    test "leaves a period that has moved on alone", context do
      read = read!(context, status: "active", current_period_end: ends(0))
      change!(read, current_period_end: ends(31))

      capture_log(fn -> SubscriptionCharge.mark_past_due(read) end)

      assert stored(read).status == "active"
    end

    test "marks the one it read", context do
      read = read!(context, status: "active", current_period_end: ends(0))

      assert {:ok, _} = SubscriptionCharge.mark_past_due(read)
      assert %{status: "past_due", renewal_attempts: 1} = stored(read)
    end
  end

  describe "end_subscription/2" do
    test "leaves a subscription paid meanwhile in service", context do
      read = read!(context, status: "past_due", current_period_end: ends(0))
      change!(read, status: "active", current_period_end: ends(31))

      capture_log(fn -> SubscriptionCharge.end_subscription(read, "Grace period expired") end)

      assert stored(read).status == "active"
    end

    test "leaves one whose pending cancellation was taken back", context do
      read =
        read!(context,
          status: "active",
          current_period_end: ends(0),
          cancel_at_period_end: true
        )

      {:ok, _} = Billing.resume_subscription(read)

      capture_log(fn -> SubscriptionCharge.end_subscription(read, "Cancelled at the end") end)

      assert stored(read).status == "active"
    end

    test "keeps the time of a cancellation made meanwhile", context do
      read = read!(context, status: "past_due", current_period_end: ends(0))
      cancelled_at = ends(-1)
      change!(read, status: "cancelled", cancelled_at: cancelled_at)

      capture_log(fn -> SubscriptionCharge.end_subscription(read, "Grace period expired") end)

      assert stored(read).cancelled_at == cancelled_at
    end

    test "ends the one it read", context do
      read = read!(context, status: "past_due", current_period_end: ends(0))

      assert {:ok, _} = SubscriptionCharge.end_subscription(read, "Grace period expired")
      assert stored(read).status == "cancelled"
    end
  end

  # The whole path: the cancellation waits for the first charge's lock and lands
  # before the job writes what the failure means.
  test "a subscription cancelled during its first charge is not charged again", context do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :charge)

      Subscription
      |> Repo.get_by!(user_uuid: context.user.uuid)
      |> Billing.cancel_subscription(immediately: true)

      conn
      |> Plug.Conn.put_status(500)
      |> Req.Test.json(%{"error" => %{"type" => "api_error", "message" => "Try again"}})
    end)

    capture_log(fn ->
      assert {:error, {:first_charge_retrying, _}} =
               Billing.create_subscription(context.user.uuid, context.attrs)
    end)

    assert_received :charge
    subscription = Repo.get_by!(Subscription, user_uuid: context.user.uuid)
    assert subscription.status == "cancelled"

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :charge)
      Req.Test.json(conn, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
    end)

    capture_log(fn ->
      SubscriptionDunningWorker.perform(%Oban.Job{
        args: %{"subscription_uuid" => subscription.uuid}
      })
    end)

    refute_received :charge
  end
end
