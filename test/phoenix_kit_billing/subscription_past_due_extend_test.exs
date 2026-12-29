defmodule PhoenixKitBilling.SubscriptionPastDueExtendTest do
  @moduledoc """
  Extend on a subscription whose period is not settled. A retry is queued for the
  period end it had, the daily run takes only active and trialing subscriptions, and
  the period's invoice is found by that end: moved, the period is never collected or
  is billed a second time. A past due subscription and one whose current period has
  an invoice are refused.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias Ecto.Adapters.SQL
  alias PhoenixKitBilling.{PaymentMethod, Subscription}
  alias PhoenixKitBilling.Workers.SubscriptionCharge
  alias PhoenixKitBilling.Workers.{SubscriptionDunningWorker, SubscriptionRenewalWorker}

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Settings.update_setting("billing_tax_enabled", "false")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    :ok
  end

  # A plan and a user with a saved card.
  defp signup! do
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

    {user, %{subscription_type_uuid: type.uuid, payment_method_uuid: method.uuid}}
  end

  defp trial! do
    {user, attrs} = signup!()

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, Map.put(attrs, :trial_days, 30))

    subscription
  end

  # Active, with its period about to end and nothing billed for it yet.
  defp due! do
    subscription = trial!()

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
    |> Repo.update!()
  end

  # Past due after a declined renewal, with its retry queued.
  defp declined! do
    subscription = due!()

    stub(402, %{"error" => %{"code" => "card_declined", "message" => "Declined"}})

    capture_log(fn ->
      SubscriptionRenewalWorker.perform(%Oban.Job{
        args: %{"subscription_uuid" => subscription.uuid}
      })
    end)

    charges()
    [retry] = all_enqueued(worker: SubscriptionDunningWorker)

    {stored(subscription), retry}
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp approve do
    stub(200, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
  end

  defp period_invoice(subscription),
    do: SubscriptionCharge.current_period_invoice(stored(subscription))

  defp refused(subscription) do
    before = stored(subscription).current_period_end

    assert {:error, :subscription_period_billed} =
             Billing.extend_subscription(stored(subscription), 30)

    assert stored(subscription).current_period_end == before
  end

  defp stub(status, answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :charge)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)
    end)
  end

  defp charges(count \\ 0) do
    receive do
      :charge -> charges(count + 1)
    after
      0 -> count
    end
  end

  describe "a past due subscription" do
    test "is not extended, and its queued retry still charges it" do
      {subscription, retry} = declined!()
      assert subscription.status == "past_due"

      refused(subscription)
      approve()
      capture_log(fn -> perform_job(SubscriptionDunningWorker, retry.args) end)

      assert charges() == 1
      assert stored(subscription).status == "active"
    end

    test "is not extended even with its invoice voided" do
      {subscription, _retry} = declined!()
      {:ok, _} = Billing.void_invoice(period_invoice(subscription), "test")

      refused(subscription)
    end

    # Why the queued retry matters: nothing else takes a past due subscription.
    test "is taken by no daily run" do
      {subscription, _retry} = declined!()

      capture_log(fn -> SubscriptionRenewalWorker.perform(%Oban.Job{args: %{}}) end)

      refute_enqueued(
        worker: SubscriptionRenewalWorker,
        args: %{subscription_uuid: subscription.uuid}
      )
    end
  end

  # A renewal job that died between the invoice and the charge, or before it moved the
  # period on, leaves the subscription active with its period billed.
  describe "an active subscription whose current period has an invoice" do
    setup do
      {subscription, _retry} = declined!()
      subscription |> Ecto.Changeset.change(%{status: "active"}) |> Repo.update!()
      %{subscription: stored(subscription)}
    end

    test "is not extended while the invoice is open", %{subscription: subscription} do
      refused(subscription)
    end

    test "is not extended once it is paid but the period has not moved",
         %{subscription: subscription} do
      {:ok, _} = Billing.mark_invoice_paid(period_invoice(subscription))

      refused(subscription)

      approve()

      capture_log(fn ->
        SubscriptionRenewalWorker.perform(%Oban.Job{
          args: %{"subscription_uuid" => subscription.uuid}
        })
      end)

      assert charges() == 0

      assert DateTime.after?(
               stored(subscription).current_period_end,
               subscription.current_period_end
             )
    end
  end

  # Extend still works wherever the current period has no invoice of its own.
  describe "an ordinary subscription is extended" do
    defp extended(subscription) do
      subscription = stored(subscription)
      assert period_invoice(subscription) == nil

      assert {:ok, extended} = Billing.extend_subscription(subscription, 30)

      assert extended.current_period_end ==
               DateTime.add(subscription.current_period_end, 30, :day)
    end

    test "on trial" do
      extended(trial!())
    end

    test "after the first charge at signup" do
      {user, attrs} = signup!()
      approve()

      {:ok, subscription} = Billing.create_subscription(user.uuid, attrs)

      assert charges() == 1
      extended(subscription)
    end

    test "after a renewal" do
      subscription = due!()
      approve()

      capture_log(fn ->
        SubscriptionRenewalWorker.perform(%Oban.Job{
          args: %{"subscription_uuid" => subscription.uuid}
        })
      end)

      assert charges() == 1
      extended(subscription)
    end
  end

  # The query given to hosts for the subscriptions Extend has already stranded.
  test "the query finds a past due subscription whose open invoice is for another end" do
    {stranded, _retry} = declined!()
    {healthy, _retry} = declined!()

    {:ok, _} =
      Billing.update_subscription(stranded, %{
        current_period_end: DateTime.add(stranded.current_period_end, 30, :day)
      })

    %{rows: rows} =
      SQL.query!(Repo, """
      SELECT DISTINCT s.uuid::text
      FROM phoenix_kit_subscriptions s
      JOIN phoenix_kit_invoices i ON i.subscription_uuid = s.uuid
      WHERE s.status = 'past_due'
        AND i.status IN ('sent', 'overdue')
        AND i.trashed_at IS NULL
        AND i.metadata->>'period_end' IS DISTINCT FROM
            to_char(s.current_period_end, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
      """)

    assert [stranded.uuid] == List.flatten(rows)
    refute healthy.uuid in List.flatten(rows)
  end
end
