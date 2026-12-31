defmodule PhoenixKitBilling.SubscriptionRefundedPeriodTest do
  @moduledoc """
  A full refund voids the period's invoice, and a void invoice is not the period's
  invoice any more. The money given back must not be taken again for the same period.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription, Transaction}
  alias PhoenixKitBilling.Providers.Types.WebhookEventData
  alias PhoenixKitBilling.WebhookProcessor

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_tax_enabled", "false")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    _owner = fixture_user()
    :ok
  end

  # -- the provider -------------------------------------------------------------

  # Every charge is sent to the test.
  defp stripe(answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      if conn.request_path == "/v1/payment_intents", do: send(test_pid, :charged)
      answer.(conn)
    end)
  end

  defp charges(count \\ 0) do
    receive do
      :charged -> charges(count + 1)
    after
      0 -> count
    end
  end

  defp succeeded do
    fn conn ->
      id = System.unique_integer([:positive])

      Req.Test.json(conn, %{
        "id" => "pi_#{id}",
        "status" => "succeeded",
        "latest_charge" => "ch_#{id}"
      })
    end
  end

  defp failed(status, error) do
    fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => error})
    end
  end

  defp server_error, do: failed(500, %{"type" => "api_error", "message" => "boom"})

  defp declined,
    do: failed(402, %{"type" => "card_error", "code" => "card_declined", "message" => "no"})

  defp key_reused,
    do: failed(400, %{"type" => "idempotency_error", "message" => "other parameters"})

  # -- subscriptions ------------------------------------------------------------

  defp card!(user) do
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

    method
  end

  defp plan! do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    type
  end

  # Active, with its period about to end and nothing billed for it yet.
  defp due!(seconds \\ 3600) do
    user = fixture_user()

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: plan!().uuid,
        payment_method_uuid: card!(user).uuid,
        trial_days: 30
      })

    ends = DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
    |> Repo.update!()
  end

  defp sign_up do
    user = fixture_user()

    capture_log(fn ->
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: plan!().uuid,
        payment_method_uuid: card!(user).uuid
      })
    end)

    Repo.get_by!(Subscription, user_uuid: user.uuid)
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp invoices(subscription) do
    Repo.all(
      from(i in Invoice,
        where: i.subscription_uuid == ^subscription.uuid,
        order_by: [asc: i.inserted_at, asc: i.uuid]
      )
    )
  end

  defp invoice(subscription), do: subscription |> invoices() |> List.last()

  defp renew(subscription) do
    capture_log(fn ->
      SubscriptionRenewalWorker.perform(%Oban.Job{
        args: %{"subscription_uuid" => subscription.uuid}
      })
    end)
  end

  # What runs next on its own: the daily run with the renewals it queues, and the
  # dunning of a subscription that is past due.
  defp run_everything(subscription) do
    Repo.delete_all(Oban.Job)

    capture_log(fn ->
      SubscriptionRenewalWorker.perform(%Oban.Job{args: %{}})

      for job <- all_enqueued(worker: SubscriptionRenewalWorker) do
        SubscriptionRenewalWorker.perform(%Oban.Job{args: job.args})
      end

      stored = stored(subscription)

      perform_job(SubscriptionDunningWorker, %{
        subscription_uuid: stored.uuid,
        period_end: DateTime.to_iso8601(stored.current_period_end)
      })
    end)
  end

  # The provider's webhook for the invoice's payment.
  defp paid_by_webhook(subscription) do
    event = %WebhookEventData{
      provider: :stripe,
      event_id: "evt_#{System.unique_integer([:positive])}",
      type: "payment.succeeded",
      data: %{
        invoice_uuid: invoice(subscription).uuid,
        amount_total: 500,
        currency: "eur",
        charge_id: "ch_hook",
        payment_intent_id: "pi_hook"
      }
    }

    capture_log(fn -> {:ok, _} = WebhookProcessor.process(event) end)
  end

  defp refund!(subscription) do
    capture_log(fn ->
      {:ok, _} =
        Billing.record_refund(
          invoice(subscription),
          %{amount: Decimal.new("5.00"), payment_method: "bank", description: "Full refund"},
          nil
        )
    end)

    assert invoice(subscription).status == "void"
    charges()
  end

  # The period is closed: the subscription moves on as after a payment, nothing is
  # asked of the card and nothing new is billed.
  defp assert_closed(subscription) do
    before = stored(subscription).current_period_end
    assert_not_charged_again(subscription)
    assert %Subscription{status: "active", grace_period_end: nil} = now = stored(subscription)
    assert DateTime.compare(now.current_period_end, before) == :gt
  end

  # Everything that runs next asks nothing of the card and bills nothing new.
  defp assert_not_charged_again(subscription) do
    count = length(invoices(subscription))
    run_everything(subscription)
    run_everything(subscription)

    assert {charges(), length(invoices(subscription))} == {0, count},
           "charged or billed again; now #{inspect(Enum.map(invoices(subscription), & &1.status))}, " <>
             "subscription #{stored(subscription).status}"
  end

  # -- the period had moved -----------------------------------------------------

  describe "a period already paid and moved on" do
    test "a renewal, then a full refund" do
      subscription = due!()
      stripe(succeeded())
      renew(subscription)

      assert DateTime.compare(
               stored(subscription).current_period_end,
               subscription.current_period_end
             ) == :gt

      refund!(subscription)

      assert_not_charged_again(subscription)
    end

    test "the first payment at signup, then a full refund" do
      stripe(succeeded())
      subscription = sign_up()
      refund!(subscription)

      assert_not_charged_again(subscription)
    end

    test "a past-due period moved on by its job, then a full refund" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      stripe(succeeded())
      run_everything(subscription)
      assert stored(subscription).status == "active"
      refund!(subscription)

      assert_not_charged_again(subscription)
    end
  end

  # -- the refund came first ----------------------------------------------------

  describe "a full refund before the period moved on" do
    # An active subscription is not moved by the payment itself: the next renewal does.
    test "of a renewal that died, paid through the webhook" do
      subscription = due!()
      stripe(fn _conn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> renew(subscription) end
      paid_by_webhook(subscription)
      assert stored(subscription).status == "active"
      refund!(subscription)
      stripe(succeeded())

      assert_closed(subscription)
    end

    test "of a past-due period, before its job ran" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      stripe(succeeded())

      assert_closed(subscription)
    end

    test "of a charge marked as possibly taken" do
      subscription = due!()
      stripe(key_reused())
      renew(subscription)

      assert %{"reason" => ":idempotency_key_reused"} =
               Invoice.payment_uncertain(invoice(subscription))

      paid_by_webhook(subscription)
      refund!(subscription)
      stripe(succeeded())

      assert_closed(subscription)
    end

    test "of the first period at signup, its charge unanswered and then reported paid" do
      stripe(server_error())
      subscription = sign_up()
      paid_by_webhook(subscription)
      refund!(subscription)
      stripe(succeeded())

      assert_closed(subscription)
    end
  end

  # -- what closes a period, and what does not ----------------------------------

  describe "the limits of a period closed by a refund" do
    test "the next period is charged once" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      stripe(succeeded())
      assert_closed(subscription)

      # Its end comes too: another end than the closed period's, which was an hour ahead.
      ends = DateTime.utc_now() |> DateTime.add(7200, :second) |> DateTime.truncate(:second)
      stored(subscription) |> Ecto.Changeset.change(current_period_end: ends) |> Repo.update!()
      count = length(invoices(subscription))
      run_everything(subscription)
      run_everything(subscription)

      assert charges() == 1
      assert length(invoices(subscription)) == count + 1
    end

    test "all that was paid of an invoice paid in part, given back, closes it too" do
      subscription = due!()
      stripe(declined())
      renew(subscription)

      capture_log(fn ->
        {:ok, _} =
          Billing.record_payment(
            invoice(subscription),
            %{amount: Decimal.new("2.00"), payment_method: "bank", description: "Part"},
            nil
          )

        {:ok, _} =
          Billing.record_refund(
            invoice(subscription),
            %{amount: Decimal.new("2.00"), payment_method: "bank", description: "Back"},
            nil
          )
      end)

      assert invoice(subscription).status == "void"
      charges()
      stripe(succeeded())

      assert_closed(subscription)
    end

    test "a partial refund leaves the invoice the period's, paid" do
      subscription = due!()
      stripe(fn _conn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> renew(subscription) end
      paid_by_webhook(subscription)

      capture_log(fn ->
        {:ok, _} =
          Billing.record_refund(
            invoice(subscription),
            %{amount: Decimal.new("2.00"), payment_method: "bank", description: "Part"},
            nil
          )
      end)

      assert %Invoice{status: "paid"} = current = invoice(subscription)
      refute current.metadata["voided_by_refund"]
      charges()
      stripe(succeeded())

      assert_closed(subscription)
    end

    test "part of a part payment given back leaves the period to be charged" do
      subscription = due!()
      stripe(declined())
      renew(subscription)

      capture_log(fn ->
        {:ok, _} =
          Billing.record_payment(
            invoice(subscription),
            %{amount: Decimal.new("3.00"), payment_method: "bank", description: "Part"},
            nil
          )

        {:ok, _} =
          Billing.record_refund(
            invoice(subscription),
            %{amount: Decimal.new("1.00"), payment_method: "bank", description: "Some back"},
            nil
          )
      end)

      assert invoice(subscription).status != "void"
      charges()
      stripe(succeeded())

      run_everything(subscription)

      assert charges() == 1
      assert [%Invoice{status: "paid"}] = invoices(subscription)
    end

    test "a refund that failed leaves the period paid, as before it" do
      subscription = due!()
      stripe(fn _conn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> renew(subscription) end
      paid_by_webhook(subscription)
      refund!(subscription)

      refund =
        Repo.one!(
          from(t in Transaction,
            where: t.invoice_uuid == ^invoice(subscription).uuid and t.amount < 0
          )
        )

      capture_log(fn ->
        {:ok, _} = Billing.reverse_failed_refund(refund, %{provider: "stripe", status: "failed"})
      end)

      assert %Invoice{status: "paid"} = current = invoice(subscription)
      refute current.metadata["voided_by_refund"]
      stripe(succeeded())

      assert_closed(subscription)
    end

    test "an invoice voided by hand is billed and charged again, as before" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.void_invoice(invoice(subscription), "by hand") end)
      charges()
      stripe(succeeded())

      run_everything(subscription)

      assert charges() == 1
      assert Enum.map(invoices(subscription), & &1.status) == ["void", "paid"]
    end

    test "a closed period is not ended over the attempts cap or the grace period" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      over = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      stored(subscription)
      |> Ecto.Changeset.change(renewal_attempts: 10, grace_period_end: over)
      |> Repo.update!()

      stripe(succeeded())

      assert_closed(subscription)
    end

    test "a subscription set to cancel is not taken as paid, nor moved on by a charge run" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      assert SubscriptionCharge.period_paid?(stored(subscription))
      capture_log(fn -> {:ok, _} = Billing.cancel_subscription(stored(subscription)) end)
      current = stored(subscription)
      stripe(succeeded())

      refute SubscriptionCharge.period_paid?(current)

      capture_log(fn ->
        assert {:ok, :skipped} =
                 SubscriptionCharge.run(current,
                   description: "Subscription renewal",
                   due?: fn _locked -> true end,
                   declined: fn _locked, reason -> {:declined, reason} end
                 )
      end)

      assert charges() == 0
      assert stored(subscription).current_period_end == current.current_period_end
    end

    test "a subscription set to cancel is not moved on, and ends" do
      subscription = due!(-60)
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      capture_log(fn -> {:ok, _} = Billing.cancel_subscription(stored(subscription)) end)
      ends = stored(subscription).current_period_end
      stripe(succeeded())

      run_everything(subscription)
      run_everything(subscription)

      assert charges() == 0
      assert [%Invoice{status: "void"}] = invoices(subscription)
      assert %Subscription{status: "cancelled", current_period_end: ^ends} = stored(subscription)
    end
  end

  # -- no plan left to move by ---------------------------------------------------

  describe "a subscription with no plan" do
    defp past_due_paid_by_hand! do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      charges()
      subscription
    end

    # Its plan's row gone from the database, the attempts used up.
    defp without_plan(subscription, attempts) do
      stored(subscription)
      |> Ecto.Changeset.change(subscription_type_uuid: nil, renewal_attempts: attempts)
      |> Repo.update!()

      stripe(succeeded())
    end

    test "and a refunded period is ended over the attempts cap, uncharged" do
      subscription = past_due_paid_by_hand!()
      refund!(subscription)
      without_plan(subscription, 10)

      run_everything(subscription)

      assert charges() == 0
      assert stored(subscription).status == "cancelled"
    end

    test "and a refunded period counts its retries until then" do
      subscription = past_due_paid_by_hand!()
      refund!(subscription)
      without_plan(subscription, 0)

      run_everything(subscription)

      assert charges() == 0
      assert %Subscription{status: "past_due", renewal_attempts: 1} = stored(subscription)
    end

    # What was paid for is not ended over a plan that is gone.
    test "and a paid period is not ended, as before" do
      subscription = past_due_paid_by_hand!()
      without_plan(subscription, 10)

      run_everything(subscription)

      assert charges() == 0
      assert %Subscription{status: "past_due", renewal_attempts: 10} = stored(subscription)
    end
  end

  # -- the refund fails while a run is on the period -----------------------------

  describe "a refund that fails between a run's two steps" do
    # Past due, its invoice paid in part and that part given back: void by the refund.
    defp refunded_part_payment! do
      subscription = due!()
      stripe(declined())
      renew(subscription)

      capture_log(fn ->
        {:ok, _} =
          Billing.record_payment(
            invoice(subscription),
            %{amount: Decimal.new("2.00"), payment_method: "bank", description: "Part"},
            nil
          )

        {:ok, _} =
          Billing.record_refund(
            invoice(subscription),
            %{amount: Decimal.new("2.00"), payment_method: "bank", description: "Back"},
            nil
          )
      end)

      assert invoice(subscription).status == "void"
      charges()
      subscription
    end

    defp fail_refund(subscription) do
      refund =
        Repo.one!(
          from(t in Transaction,
            where: t.invoice_uuid == ^invoice(subscription).uuid and t.amount < 0
          )
        )

      {:ok, _} = Billing.reverse_failed_refund(refund, %{provider: "stripe", status: "failed"})
    end

    # Paid in full again, there is nothing to charge: the run moves on at once.
    test "of an invoice paid in full moves the period on, uncharged" do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      before = stored(subscription).current_period_end
      stripe(succeeded())

      due? = fn _locked ->
        unless Repo.in_transaction?(), do: fail_refund(subscription)
        true
      end

      capture_log(fn ->
        assert {:ok, %Subscription{status: "active"}} =
                 SubscriptionCharge.run(stored(subscription),
                   description: "Subscription renewal",
                   due?: due?,
                   declined: fn _locked, reason -> {:declined, reason} end
                 )
      end)

      assert charges() == 0
      assert invoice(subscription).status == "paid"
      assert DateTime.compare(stored(subscription).current_period_end, before) == :gt
    end

    test "leaves the invoice, payable again, to the next run" do
      subscription = refunded_part_payment!()
      stripe(succeeded())

      # `due?` is asked in both steps and between them, outside any transaction:
      # there the refund fails at the provider.
      due? = fn _locked ->
        unless Repo.in_transaction?(), do: fail_refund(subscription)
        true
      end

      capture_log(fn ->
        assert {:ok, :skipped} =
                 SubscriptionCharge.run(stored(subscription),
                   description: "Subscription renewal",
                   due?: due?,
                   declined: fn _locked, reason -> {:declined, reason} end
                 )
      end)

      assert charges() == 0
      assert %Invoice{status: "sent"} = current = invoice(subscription)
      refute Invoice.payment_uncertain(current)

      # The next run takes it as any other: marked before the card is asked.
      stripe(fn _conn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> run_everything(subscription) end

      assert charges() == 1

      assert %{"reason" => ":charge_started", "request" => %{"amount" => "3.00"}} =
               Invoice.payment_uncertain(invoice(subscription))
    end
  end

  # -- which invoice closes it, and for how long --------------------------------

  describe "the invoice that closes a period" do
    # A past-due period paid by hand and given back before anything moved it.
    defp refunded_past_due! do
      subscription = due!()
      stripe(declined())
      renew(subscription)
      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      refund!(subscription)
      subscription
    end

    test "is this subscription's, not another's with the same end" do
      refunded = refunded_past_due!()
      other = due!()

      other =
        other
        |> Ecto.Changeset.change(current_period_end: stored(refunded).current_period_end)
        |> Repo.update!()

      stripe(succeeded())
      refute SubscriptionCharge.period_paid?(other)
      run_everything(other)

      assert charges() == 1
      assert [%Invoice{status: "paid"}] = invoices(other)
    end

    test "is not the refunded one while another invoice of the period stands" do
      subscription = refunded_past_due!()
      refunded = invoice(subscription)

      capture_log(fn ->
        {:ok, _} =
          Billing.create_invoice(refunded.user_uuid, %{
            subscription_uuid: subscription.uuid,
            total: Decimal.new("5.00"),
            subtotal: Decimal.new("5.00"),
            currency: "EUR",
            status: "sent",
            metadata: Map.take(refunded.metadata, ["period_end", "interval", "interval_count"])
          })
      end)

      stripe(succeeded())
      refute SubscriptionCharge.period_paid?(stored(subscription))
      run_everything(subscription)

      assert charges() == 1
      assert Enum.map(invoices(subscription), & &1.status) == ["void", "paid"]
    end

    # The refunded invoice says a year, the plan says a month. Three ways close a period:
    # the dunning job a past-due one, a charge run an active one, and a job that was
    # about to mark it past due.
    for {how, status} <- [
          {:dunning_job, "past_due"},
          {:charge_run, "active"},
          {:late_past_due_mark, "active"}
        ] do
      test "moves the subscription by its own length (#{how})" do
        subscription = refunded_past_due!()
        refunded = invoice(subscription)

        refunded
        |> Ecto.Changeset.change(
          metadata: Map.merge(refunded.metadata, %{"interval" => "year", "interval_count" => 1})
        )
        |> Repo.update!()

        current =
          stored(subscription)
          |> Ecto.Changeset.change(status: unquote(status))
          |> Repo.update!()

        stripe(succeeded())
        close_by(unquote(how), current)

        assert charges() == 0
        moved = stored(subscription)
        assert moved.status == "active"

        assert DateTime.diff(moved.current_period_end, current.current_period_end, :day) > 360
      end
    end

    defp close_by(:dunning_job, current) do
      capture_log(fn ->
        perform_job(SubscriptionDunningWorker, %{
          subscription_uuid: current.uuid,
          period_end: DateTime.to_iso8601(current.current_period_end)
        })
      end)
    end

    defp close_by(:charge_run, current), do: renew(current)

    defp close_by(:late_past_due_mark, current) do
      {:ok, _} = SubscriptionCharge.mark_past_due(current)
    end
  end
end
