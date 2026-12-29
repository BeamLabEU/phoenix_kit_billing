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

  alias Ecto.Adapters.SQL
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{PaymentMethod, Subscription}

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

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
    # A test may build two of these: only this one's retry.
    [retry] =
      all_enqueued(
        worker: SubscriptionDunningWorker,
        args: %{subscription_uuid: subscription.uuid}
      )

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

  # The query given to hosts for the subscriptions Extend has already stranded: past
  # due, with a period invoice, and none for the period it is in now.
  @stranded """
  SELECT s.uuid::text
  FROM phoenix_kit_subscriptions s
  WHERE s.status = 'past_due'
    AND EXISTS (
      SELECT 1 FROM phoenix_kit_invoices i
      WHERE i.subscription_uuid = s.uuid AND i.status <> 'void' AND i.trashed_at IS NULL
        AND i.metadata->>'period_end' IS NOT NULL)
    AND NOT EXISTS (
      SELECT 1 FROM phoenix_kit_invoices i
      WHERE i.subscription_uuid = s.uuid AND i.status <> 'void' AND i.trashed_at IS NULL
        AND i.metadata->>'period_end' =
            to_char(s.current_period_end AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
  """

  defp move_end!(subscription, days) do
    {:ok, moved} =
      Billing.update_subscription(subscription, %{
        current_period_end: DateTime.add(subscription.current_period_end, days, :day)
      })

    moved
  end

  test "the query finds the stranded ones and no healthy one, in any time zone" do
    {stranded, _retry} = declined!()
    {stranded_paid, _retry} = declined!()
    {healthy, _retry} = declined!()
    {healthy_with_an_old_one, _retry} = declined!()

    move_end!(stranded, 30)

    {:ok, _} = Billing.mark_invoice_paid(period_invoice(stranded_paid))
    move_end!(stranded_paid, 30)

    old = DateTime.add(healthy_with_an_old_one.current_period_end, -30, :day)

    {:ok, _} =
      Billing.create_invoice(healthy_with_an_old_one.user_uuid, %{
        subscription_uuid: healthy_with_an_old_one.uuid,
        total: Decimal.new("5.00"),
        currency: "EUR",
        status: "sent",
        metadata: %{"period_end" => DateTime.to_iso8601(old)}
      })

    SQL.query!(Repo, "SET LOCAL TIME ZONE 'Europe/Tallinn'")
    %{rows: rows} = SQL.query!(Repo, @stranded)

    assert Enum.sort(List.flatten(rows)) == Enum.sort([stranded.uuid, stranded_paid.uuid])
    refute healthy.uuid in List.flatten(rows)
  end
end
