defmodule PhoenixKitBilling.SubscriptionBillingTest do
  @moduledoc """
  The renewal and dunning workers over a stubbed Stripe: what reaches the card, the
  ledger and the subscription.

  A renewal leaves an open invoice when the card is declined, and dunning used to
  charge the plan price past it: the money came in with no invoice and no ledger
  row, and the invoice stayed open. The invoice of the period is what both workers
  charge now, committed before the provider call, so a retry finds it.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKit.Settings.Setting
  alias PhoenixKitBilling, as: Billing

  alias PhoenixKitBilling.{
    Invoice,
    PaymentMethod,
    Providers,
    Subscription,
    Transaction,
    WebhookProcessor
  }

  alias PhoenixKitBilling.Web.Components.SubscriptionHelpers

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    :ok
  end

  # `during` runs where the provider would be answering, so a test can change the
  # world between the charge and what follows it.
  defp approve(during \\ fn -> :ok end) do
    stub(fn conn ->
      during.()
      id = System.unique_integer([:positive])

      Req.Test.json(conn, %{
        "id" => "pi_#{id}",
        "status" => "succeeded",
        "latest_charge" => "ch_#{id}"
      })
    end)
  end

  defp decline do
    stub(fn conn ->
      conn
      |> Plug.Conn.put_status(402)
      |> Req.Test.json(%{"error" => %{"code" => "card_declined", "message" => "Declined"}})
    end)
  end

  defp stub(answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:charge, URI.decode_query(body), idempotency_key(conn)})
      answer.(conn)
    end)
  end

  defp idempotency_key(conn) do
    conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
  end

  defp subscription!(attrs \\ %{}) do
    user = fixture_user()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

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

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        payment_method_uuid: method.uuid,
        trial_days: 30
      })

    subscription
    |> Ecto.Changeset.change(
      Map.merge(
        %{status: "active", trial_end: nil, current_period_end: in_seconds(3600)},
        attrs
      )
    )
    |> Repo.update!()
  end

  defp in_seconds(seconds) do
    DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.truncate(:second)
  end

  defp past_due_subscription! do
    subscription = subscription!()
    decline()
    {:ok, _} = renew(subscription)
    flush_charges()
    Repo.delete_all(Oban.Job)
    reload(subscription)
  end

  defp renew(subscription) do
    SubscriptionRenewalWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp dun(subscription) do
    SubscriptionDunningWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp reload(subscription), do: Repo.get!(Subscription, subscription.uuid)

  # The charge's mark is older than a live charge could be.
  defp age_charge(invoice) do
    stored = Repo.get!(Invoice, invoice.uuid)
    hour_ago = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.to_iso8601()
    metadata = put_in(stored.metadata, ["payment_uncertain", "at"], hour_ago)
    stored |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  defp invoices(subscription) do
    Repo.all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid))
  end

  defp ledger(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid))
  end

  defp flush_charges(acc \\ []) do
    receive do
      {:charge, body, key} -> flush_charges([{body, key} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp dunning_jobs, do: all_enqueued(worker: SubscriptionDunningWorker)

  describe "a renewal" do
    test "puts the charge on the ledger and starts the next period" do
      subscription = subscription!()
      approve()

      assert {:ok, _} = renew(subscription)

      assert [%Invoice{status: "paid"} = invoice] = invoices(subscription)
      assert invoice.subscription_uuid == subscription.uuid
      assert [%Transaction{provider_transaction_id: "ch_" <> _} = row] = ledger(invoice)
      assert Decimal.equal?(row.amount, "5.00")

      renewed = reload(subscription)
      assert renewed.status == "active"
      assert renewed.current_period_start == subscription.current_period_end
      assert DateTime.compare(renewed.current_period_end, subscription.current_period_end) == :gt
    end

    test "names its invoice to the provider, so the webhook can find it" do
      subscription = subscription!()
      approve()

      assert {:ok, _} = renew(subscription)

      assert [%Invoice{uuid: uuid}] = invoices(subscription)
      assert [{%{"metadata[invoice_uuid]" => ^uuid}, _key}] = flush_charges()
    end

    test "declined, leaves the invoice open for dunning" do
      subscription = subscription!()
      decline()

      assert {:ok, _} = renew(subscription)

      assert [%Invoice{status: "sent"} = invoice] = invoices(subscription)
      assert invoice.subscription_uuid == subscription.uuid
      assert ledger(invoice) == []

      assert %Subscription{status: "past_due", renewal_attempts: 1} = reload(subscription)
      assert [_job] = dunning_jobs()
    end

    test "after a crash past the charge, retries on the same invoice with the same key" do
      subscription = subscription!()
      approve(fn -> raise "the node went down" end)

      assert_raise RuntimeError, fn -> renew(subscription) end

      # The transaction around the charge is gone, the invoice is not.
      assert [%Invoice{status: "sent"} = invoice] = invoices(subscription)

      # Not while the charge may still be running.
      approve()
      assert {:snooze, _} = renew(subscription)

      age_charge(invoice)
      assert {:ok, _} = renew(subscription)

      assert [%Invoice{status: "paid", uuid: uuid}] = invoices(subscription)
      assert uuid == invoice.uuid

      assert [{_first, key}, {_second, key}] = flush_charges()
      assert is_binary(key)
    end

    test "after a crash past the charge, is paid by the charge's webhook, not a second charge" do
      subscription = subscription!()
      approve(fn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> renew(subscription) end

      # What Stripe was told is what its event comes back with.
      assert [{charged, _key}] = flush_charges()

      payload = %{
        "id" => "evt_#{System.unique_integer([:positive])}",
        "type" => "payment_intent.succeeded",
        "data" => %{
          "object" => %{
            "id" => "pi_crashed",
            "latest_charge" => "ch_crashed",
            "amount" => 500,
            "currency" => "eur",
            "metadata" => %{"invoice_uuid" => charged["metadata[invoice_uuid]"]}
          }
        }
      }

      {:ok, event} = Providers.handle_webhook_event(:stripe, payload)
      assert {:ok, _} = WebhookProcessor.process(event)

      approve()
      assert {:ok, _} = renew(subscription)

      assert flush_charges() == []
      assert [%Invoice{status: "paid"} = invoice] = invoices(subscription)
      assert [%Transaction{provider_transaction_id: "ch_crashed"}] = ledger(invoice)
      assert DateTime.compare(reload(subscription).current_period_end, in_seconds(3600)) == :gt
    end

    test "that the ledger refuses after the charge goes past due, with no dunning" do
      subscription = subscription!()

      approve(fn ->
        Repo.update_all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid),
          set: [status: "void"]
        )
      end)

      log =
        capture_log(fn ->
          result = renew(subscription)
          refute match?({:error, _}, result)
        end)

      assert log =~ "failed to record it"

      # Past due, so no renewal picks it up, and nothing scheduled to charge it again.
      assert %Subscription{status: "past_due"} = reload(subscription)
      assert dunning_jobs() == []
      assert [%Invoice{status: "sent"}] = invoices(subscription)
    end

    test "does not charge a subscription paused since the job was queued" do
      subscription = subscription!(%{status: "paused"})
      approve()

      assert {:ok, _} = renew(subscription)

      assert flush_charges() == []
      assert invoices(subscription) == []
      assert reload(subscription).status == "paused"
    end

    test "commits the invoice before the provider call, so no counter waits on it" do
      handler_id = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:phoenix_kit_billing, :test, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          step =
            cond do
              query == "begin" -> :begin
              query == "commit" -> :commit
              query =~ ~r/^INSERT .*phoenix_kit_invoices/ -> :invoice_insert
              true -> nil
            end

          if step && self() == test_pid, do: send(test_pid, {:step, step})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      subscription = subscription!()
      approve(fn -> send(test_pid, {:step, :charge}) end)
      assert {:ok, _} = renew(subscription)

      steps = flush_steps()
      before_charge = Enum.take_while(steps, &(&1 != :charge))

      assert :commit in Enum.drop_while(before_charge, &(&1 != :invoice_insert))
    end

    defp flush_steps(acc \\ []) do
      receive do
        {:step, step} -> flush_steps([step | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end
  end

  describe "a subscription set to cancel at the period end" do
    defp fan_out, do: SubscriptionRenewalWorker.perform(%Oban.Job{args: %{}})

    defp queued?(subscription) do
      all_enqueued(worker: SubscriptionRenewalWorker)
      |> Enum.any?(&(&1.args["subscription_uuid"] == subscription.uuid))
    end

    test "is ended by the daily run once the period is over, and not charged" do
      subscription =
        subscription!(%{cancel_at_period_end: true, current_period_end: in_seconds(-3600)})

      approve()

      assert :ok = fan_out()
      assert queued?(subscription)

      assert {:ok, _} = renew(subscription)

      assert %Subscription{status: "cancelled"} = reload(subscription)
      assert flush_charges() == []
    end

    test "is left alone by the daily run while the period lasts" do
      subscription = subscription!(%{cancel_at_period_end: true})

      assert :ok = fan_out()

      refute queued?(subscription)
    end

    test "is not ended early by a job queued before the flag was set" do
      subscription = subscription!(%{cancel_at_period_end: true})
      approve()

      assert {:ok, _} = renew(subscription)

      assert %Subscription{status: "active"} = reload(subscription)
      assert flush_charges() == []
    end

    test "that is paused still ends with its period" do
      subscription =
        subscription!(%{
          status: "paused",
          cancel_at_period_end: true,
          current_period_end: in_seconds(-3600)
        })

      assert :ok = fan_out()
      assert queued?(subscription)

      assert {:ok, _} = renew(subscription)

      assert %Subscription{status: "cancelled"} = reload(subscription)
    end
  end

  describe "a dunning retry" do
    test "pays the invoice the renewal left open" do
      subscription = past_due_subscription!()
      [open] = invoices(subscription)
      approve()

      assert {:ok, _} = dun(subscription)

      assert [%Invoice{status: "paid", uuid: uuid} = paid] = invoices(subscription)
      assert uuid == open.uuid
      assert [%Transaction{provider_transaction_id: "ch_" <> _}] = ledger(paid)

      assert %Subscription{status: "active", renewal_attempts: 0} = reload(subscription)
    end

    test "makes the invoice when the period has none" do
      subscription = subscription!(%{status: "past_due", renewal_attempts: 1})
      approve()

      assert {:ok, _} = dun(subscription)

      assert [%Invoice{status: "paid"} = invoice] = invoices(subscription)
      assert invoice.subscription_uuid == subscription.uuid
      assert [_row] = ledger(invoice)
    end

    test "does not charge an invoice paid by other means, and moves the subscription on" do
      subscription = past_due_subscription!()
      [open] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(open)
      approve()

      assert {:ok, _} = dun(subscription)

      assert flush_charges() == []
      assert [%Invoice{status: "paid"}] = invoices(subscription)
      assert %Subscription{status: "active"} = reload(subscription)
    end

    test "after a void of the invoice makes another, as the subscription is still owed" do
      subscription = past_due_subscription!()
      [voided] = invoices(subscription)
      assert {:ok, _} = Billing.void_invoice(voided)
      approve()

      assert {:ok, _} = dun(subscription)

      assert [%Invoice{status: "paid"} = paid] =
               Enum.reject(invoices(subscription), &(&1.uuid == voided.uuid))

      assert [_row] = ledger(paid)
    end

    test "declined, waits for its next day instead of having Oban retry it" do
      subscription = past_due_subscription!()
      decline()

      result = dun(subscription)

      refute match?({:error, _}, result)
      assert %Subscription{status: "past_due", renewal_attempts: 2} = reload(subscription)
      assert [%Oban.Job{state: "scheduled"}] = dunning_jobs()
    end

    test "uses a new key after a decline, or the provider would replay the decline" do
      subscription = past_due_subscription!()
      decline()
      dun(subscription)
      Repo.delete_all(Oban.Job)
      dun(reload(subscription))

      assert [{_first, one}, {_second, other}] = flush_charges()
      assert one != other
    end

    test "that is the last one still ends in a cancelled subscription and a void invoice" do
      subscription = past_due_subscription!()
      decline()

      # Default of three attempts: the renewal and two retries.
      dun(reload(subscription))
      Repo.delete_all(Oban.Job)
      dun(reload(subscription))

      assert %Subscription{status: "past_due", renewal_attempts: 3} = reload(subscription)
      assert [_final_run] = dunning_jobs()
      Repo.delete_all(Oban.Job)

      assert {:ok, _} = dun(reload(subscription))

      assert %Subscription{status: "cancelled"} = reload(subscription)
      assert [%Invoice{status: "void"}] = invoices(subscription)
      assert dunning_jobs() == []
    end

    test "at the last attempt, a period paid by bank transfer moves on instead of ending" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(invoice)
      Repo.delete_all(Oban.Job)

      subscription
      |> reload()
      |> Ecto.Changeset.change(renewal_attempts: 3)
      |> Repo.update!()

      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert flush_charges() == []
      assert [%Invoice{status: "paid"}] = invoices(subscription)
    end

    test "paying an invoice of another period queues no retry off the schedule" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)

      # not the current period's any more: the run it queued would find the period
      # unpaid and charge the card a second time that day
      Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
        set: [metadata: %{"period_end" => "2020-01-01T00:00:00Z"}]
      )

      assert {:ok, _} = Billing.mark_invoice_paid(Repo.get!(Invoice, invoice.uuid))
      assert dunning_jobs() == []
    end

    test "a queued paid-period retry does not charge a later unpaid period" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(invoice)
      assert [paid_period_job] = dunning_jobs()

      # Another retry moves the paid period on before this job runs. The next
      # renewal fails too, so the subscription is past due again, for a new period.
      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      decline()
      assert {:ok, %Subscription{status: "past_due"} = later} = renew(reload(subscription))
      flush_charges()
      approve()

      assert :ok = SubscriptionDunningWorker.perform(paid_period_job)
      assert flush_charges() == []
      assert reload(subscription).current_period_end == later.current_period_end
      assert reload(subscription).renewal_attempts == later.renewal_attempts
      assert Enum.count(invoices(subscription), &(&1.status == "paid")) == 1

      assert Enum.any?(dunning_jobs(), fn job ->
               job.state == "scheduled" and
                 job.args["period_end"] == DateTime.to_iso8601(later.current_period_end)
             end)
    end

    test "does not charge a period that changed after the initial dunning read" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(invoice)
      later_period_end = DateTime.add(subscription.current_period_end, 30, :day)

      after_dunning_read(fn ->
        Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
          set: [current_period_end: later_period_end]
        )
      end)

      approve()
      assert {:ok, :skipped} = dun(subscription)
      assert flush_charges() == []
      assert reload(subscription).current_period_end == later_period_end
      assert [%Invoice{status: "paid"}] = invoices(subscription)
    end

    test "a paid period that cannot move on is retried without counting an attempt" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(invoice)
      Repo.delete_all(Oban.Job)

      # what `SubscriptionCharge` declines under the locks after the paid check; a
      # refund landing in between takes the same callback
      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [subscription_type_uuid: nil]
      )

      before = reload(subscription)
      assert {:ok, {:declined, :no_plan}} = dun(before)
      assert %Subscription{status: "past_due", renewal_attempts: attempts} = reload(subscription)
      assert attempts == before.renewal_attempts
      assert [%Oban.Job{state: "scheduled"}] = dunning_jobs()
    end

    # `dun/1` calls the worker directly, so the row Oban would be running is not in
    # the table. The payment queues that row and Oban marks it executing before
    # `perform/1`; uniqueness that counts `:executing` then drops the next day.
    test "a paid period that cannot move on still queues the next day while that retry is running" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(invoice)
      assert [%Oban.Job{state: "available"} = running] = dunning_jobs()

      {1, _} =
        Repo.update_all(from(j in Oban.Job, where: j.id == ^running.id),
          set: [state: "executing"]
        )

      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [subscription_type_uuid: nil]
      )

      before = reload(subscription)
      assert {:ok, {:declined, :no_plan}} = dun(before)
      assert reload(subscription).renewal_attempts == before.renewal_attempts

      # `all_enqueued/1` hides an executing job, which is the row this has to keep.
      states =
        Oban.Job
        |> where([j], j.worker == ^inspect(SubscriptionDunningWorker))
        |> Repo.all()
        |> Enum.map(& &1.state)
        |> Enum.sort()

      assert states == ["executing", "scheduled"]
    end

    test "a decline does not queue a second retry while one is already scheduled" do
      subscription = past_due_subscription!()
      decline()

      assert {:ok, _} = dun(subscription)
      assert [_scheduled] = dunning_jobs()

      assert {:ok, _} = dun(reload(subscription))
      assert [%Oban.Job{state: "scheduled"}] = dunning_jobs()
    end

    test "giving up leaves an invoice with money on it for an operator" do
      subscription = past_due_subscription!()
      [invoice] = invoices(subscription)

      assert {:ok, _} =
               Billing.record_payment(invoice, %{amount: "2.00", payment_method: "bank"}, nil)

      subscription
      |> reload()
      |> Ecto.Changeset.change(renewal_attempts: 3)
      |> Repo.update!()

      log = capture_log(fn -> assert {:ok, _} = dun(subscription) end)

      assert log =~ "left open"
      assert %Subscription{status: "cancelled"} = reload(subscription)
      assert [%Invoice{status: "sent"}] = invoices(subscription)
    end

    test "after a charge that could not be recorded, does not charge again" do
      subscription = past_due_subscription!()

      approve(fn ->
        Repo.update_all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid),
          set: [status: "void"]
        )
      end)

      log =
        capture_log(fn ->
          result = dun(subscription)
          refute match?({:error, _}, result)
        end)

      assert log =~ "failed to record it"
      assert %Subscription{status: "past_due"} = reload(subscription)
      assert dunning_jobs() == []
    end

    # Attach the card after dunning reads the subscription, before the charge
    # reloads it under its lock. The initial struct still has no payment method.
    defp attach_card_after_dunning_read(subscription) do
      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [payment_method_uuid: nil]
      )

      after_dunning_read(fn ->
        Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
          set: [payment_method_uuid: subscription.payment_method_uuid]
        )

        send(self(), :card_attached)
      end)
    end

    defp after_dunning_read(fun) do
      handler_id = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler_id,
        [:phoenix_kit_billing, :test, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test_pid and query =~ ~s(FROM "phoenix_kit_subscriptions") do
            :telemetry.detach(handler_id)
            fun.()
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    test "counts a card decline when the card was attached after the initial read" do
      subscription = past_due_subscription!()
      attach_card_after_dunning_read(subscription)
      decline()

      assert {:ok, {:declined, _reason}} = dun(subscription)
      assert_received :card_attached
      assert [_charge] = flush_charges()
      assert reload(subscription).renewal_attempts == subscription.renewal_attempts + 1
      assert [%Oban.Job{state: "scheduled"}] = dunning_jobs()
    end

    test "does not retry an unrecorded charge on a card attached after the initial read" do
      subscription = past_due_subscription!()
      attach_card_after_dunning_read(subscription)

      approve(fn ->
        Repo.update_all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid),
          set: [status: "void"]
        )
      end)

      capture_log(fn ->
        assert {:ok, {:charged_not_recorded, _reason}} = dun(subscription)
      end)

      assert_received :card_attached
      assert [_charge] = flush_charges()
      assert reload(subscription).status == "past_due"
      assert dunning_jobs() == []
    end

    test "without a usable card does not fail the job, and comes back" do
      subscription = past_due_subscription!()

      Repo.update_all(from(p in PaymentMethod, where: p.user_uuid == ^subscription.user_uuid),
        set: [status: "removed"]
      )

      result = dun(subscription)

      refute match?({:error, _}, result)
      assert flush_charges() == []
      assert [_next] = dunning_jobs()
    end
  end

  describe "a subscription paid by invoice, without a card" do
    # bank transfer: the renewal makes the period's invoice, nothing can be charged,
    # and the subscriber pays the invoice, which an operator marks paid
    defp invoiced_subscription! do
      subscription = renewed_without_card!()
      Repo.delete_all(Oban.Job)
      subscription
    end

    # with the retry the renewal scheduled for tomorrow still queued
    defp renewed_without_card! do
      subscription = subscription!()

      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [payment_method_uuid: nil]
      )

      {:ok, _} = renew(subscription)
      reload(subscription)
    end

    defp job_states, do: dunning_jobs() |> Enum.map(& &1.state) |> Enum.sort()

    test "is past due with the period's invoice open after the renewal" do
      subscription = invoiced_subscription!()
      assert %Subscription{status: "past_due"} = subscription
      assert [%Invoice{status: status}] = invoices(subscription)
      assert status in ["draft", "sent"]
    end

    test "marking the invoice paid queues a retry, which starts the next period without a charge" do
      subscription = invoiced_subscription!()
      [open] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(open)
      assert [_job] = dunning_jobs()

      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert flush_charges() == []
      renewed = reload(subscription)
      assert renewed.status == "active"
      assert DateTime.compare(renewed.current_period_end, subscription.current_period_end) == :gt
    end

    test "marking the invoice paid queues a retry now, beside the one scheduled for tomorrow" do
      subscription = renewed_without_card!()
      assert job_states() == ["scheduled"]
      [open] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(open)
      assert job_states() == ["available", "scheduled"]
    end

    test "a second mark-paid is refused and queues nothing more" do
      subscription = renewed_without_card!()
      [open] = invoices(subscription)
      assert {:ok, _} = Billing.mark_invoice_paid(open)
      assert {:error, :invoice_not_payable} = Billing.mark_invoice_paid(open)
      assert job_states() == ["available", "scheduled"]
    end

    test "a payment recorded for the whole amount queues a retry" do
      subscription = invoiced_subscription!()
      [open] = invoices(subscription)

      assert {:ok, _} =
               Billing.record_payment(
                 open,
                 %{amount: Decimal.to_string(open.total), payment_method: "bank"},
                 nil
               )

      assert [%Oban.Job{state: "available"}] = dunning_jobs()
      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert flush_charges() == []
    end

    test "a part payment queues nothing" do
      subscription = invoiced_subscription!()
      [open] = invoices(subscription)

      assert {:ok, _} =
               Billing.record_payment(open, %{amount: "1.00", payment_method: "bank"}, nil)

      assert dunning_jobs() == []
    end

    test "marking it paid inside a transaction queues nothing" do
      subscription = invoiced_subscription!()
      [open] = invoices(subscription)
      assert {:ok, {:ok, _}} = Repo.transaction(fn -> Billing.mark_invoice_paid(open) end)
      assert dunning_jobs() == []
    end

    test "after a void of the invoice, a retry issues another and counts no attempt" do
      subscription = invoiced_subscription!()
      [voided] = invoices(subscription)
      assert {:ok, _} = Billing.void_invoice(voided)

      assert {:ok, :no_payment_method} = dun(subscription)

      assert [%Invoice{status: "sent"}] =
               Enum.reject(invoices(subscription), &(&1.uuid == voided.uuid))

      assert reload(subscription).renewal_attempts == subscription.renewal_attempts
      assert flush_charges() == []
    end

    test "unpaid, a retry waits for the next day and counts no attempt" do
      subscription = invoiced_subscription!()
      assert {:ok, :no_payment_method} = dun(subscription)
      assert %Subscription{status: "past_due", renewal_attempts: attempts} = reload(subscription)
      assert attempts == subscription.renewal_attempts
      assert [_next] = dunning_jobs()
      assert flush_charges() == []
    end

    test "a card renewal that pays its invoice queues no extra retry" do
      subscription = subscription!()
      approve()
      assert {:ok, %Subscription{status: "active"}} = renew(subscription)
      assert dunning_jobs() == []
    end
  end

  describe "SubscriptionCharge.run/2 between its two transactions" do
    # Asked once per transaction. Whatever happens in between, as a second worker
    # would, is what the second answer has to catch before the card is touched.
    defp due_then(subscription, then) do
      calls = :counters.new(1, [])

      fn _locked ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) == 1, do: true, else: then.(subscription)
      end
    end

    defp run(subscription, due?) do
      SubscriptionCharge.run(reload(subscription),
        description: "Test",
        due?: due?,
        declined: fn _locked, reason -> {:declined, reason} end
      )
    end

    test "asks again under the lock, and charges nothing when it is no longer due" do
      subscription = subscription!()
      approve()

      assert {:ok, :skipped} = run(subscription, due_then(subscription, fn _ -> false end))

      assert flush_charges() == []
      assert [%Invoice{status: "sent"}] = invoices(subscription)
    end

    test "does not charge an invoice voided since it was found" do
      subscription = subscription!()
      approve()

      due? =
        due_then(subscription, fn subscription ->
          Repo.update_all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid),
            set: [status: "void"]
          )

          true
        end)

      assert {:declined, :invoice_not_payable} = run(subscription, due?)
      assert flush_charges() == []
    end
  end

  # What readable settings buy the subscriber. None of this may move when the way the
  # settings are read changes: same charges, same grace period, same number of tries.
  describe "with readable dunning settings" do
    for {grace, days} <- [{nil, 3}, {"0", 0}, {"7", 7}, {"365", 365}] do
      test "a declined renewal gives #{days} days of grace for #{inspect(grace)}" do
        put_setting("billing_subscription_grace_days", unquote(grace))
        subscription = subscription!()
        decline()

        assert {:ok, _} = renew(subscription)

        assert charges() == [{"500", "eur"}]
        assert [%Invoice{status: "sent"} = invoice] = invoices(subscription)
        assert Decimal.equal?(invoice.total, "5.00")

        assert %Subscription{status: "past_due", renewal_attempts: 1} =
                 past_due = reload(subscription)

        assert_days_from_now(past_due.grace_period_end, unquote(days))
      end
    end

    # The renewal is the first attempt, and dunning takes the rest up to the cap.
    for {cap, attempts} <- [{nil, 3}, {"0", 1}, {"1", 1}, {"5", 5}] do
      test "dunning charges #{attempts} times in all for a cap of #{inspect(cap)}" do
        put_setting("billing_dunning_max_attempts", unquote(cap))
        put_setting("billing_subscription_grace_days", "30")

        assert charges_until_cancelled(past_due_subscription!()) ==
                 List.duplicate({"500", "eur"}, unquote(attempts) - 1)
      end
    end

    test "an approved renewal takes the price and no more" do
      put_setting("billing_subscription_grace_days", "7")
      put_setting("billing_dunning_max_attempts", "5")
      subscription = subscription!()
      approve()

      assert {:ok, _} = renew(subscription)

      assert charges() == [{"500", "eur"}]
      assert [%Invoice{status: "paid"} = invoice] = invoices(subscription)
      assert [%Transaction{} = row] = ledger(invoice)
      assert Decimal.equal?(row.amount, "5.00")
      assert %Subscription{status: "active", grace_period_end: nil} = reload(subscription)
    end
  end

  # Typed by hand into a settings row. These run after the card was asked, so a raise
  # there fails the job with the charge already made, and Oban runs it again.
  describe "with a dunning setting that is not a usable number" do
    for {grace, days} <- [
          {"", 3},
          {"abc", 3},
          {" 5", 3},
          {"-5", 0},
          {"-99999999999999999999", 0},
          {"99999999999999999999", 36_500}
        ] do
      test "a declined renewal still goes past due for grace #{inspect(grace)}" do
        put_setting("billing_subscription_grace_days", unquote(grace))
        subscription = subscription!()
        decline()

        assert {:ok, _} = renew(subscription)

        assert charges() == [{"500", "eur"}]

        assert %Subscription{status: "past_due", renewal_attempts: 1} =
                 past_due = reload(subscription)

        assert_days_from_now(past_due.grace_period_end, unquote(days))
        assert [_job] = dunning_jobs()
      end
    end

    test "an unrecorded charge is left past due and not asked for again" do
      put_setting("billing_subscription_grace_days", "abc")
      subscription = subscription!()

      approve(fn ->
        Repo.update_all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid),
          set: [status: "void"]
        )
      end)

      capture_log(fn -> renew(subscription) end)

      assert charges() == [{"500", "eur"}]
      assert %Subscription{status: "past_due"} = past_due = reload(subscription)
      assert_days_from_now(past_due.grace_period_end, 3)
      assert dunning_jobs() == []

      capture_log(fn -> renew(past_due) end)
      assert charges() == []
    end

    for cap <- ["", "abc"] do
      test "dunning keeps to three attempts for a cap of #{inspect(cap)}" do
        put_setting("billing_dunning_max_attempts", unquote(cap))

        assert charges_until_cancelled(past_due_subscription!()) ==
                 List.duplicate({"500", "eur"}, 2)
      end
    end

    # As before: nothing to retry with, so dunning ends it without touching the card.
    test "a negative cap charges no retry" do
      put_setting("billing_dunning_max_attempts", "-1")

      assert charges_until_cancelled(past_due_subscription!()) == []
    end

    test "a huge cap leaves the end to the grace period" do
      put_setting("billing_dunning_max_attempts", "99999999999999999999")
      subscription = past_due_subscription!()
      decline()

      assert {:ok, _} = dun(subscription)

      assert charges() == [{"500", "eur"}]
      assert %Subscription{status: "past_due", renewal_attempts: 2} = reload(subscription)
    end
  end

  # Core seeds both dunning rows with "3", so unset means taking the row away.
  defp put_setting(key, nil) do
    Repo.delete_all(from(s in Setting, where: s.key == ^key))
    assert Settings.get_setting(key) == nil
  end

  # Written into the row as a hand edit would leave it: `update_setting/2` turns a
  # blank string into NULL, which reads as unset.
  defp put_setting(key, value) do
    {:ok, _} = Settings.update_setting(key, "unset")
    {1, _} = Repo.update_all(from(s in Setting, where: s.key == ^key), set: [value: value])
  end

  # Amount (minor units) and currency of every charge request the provider got.
  defp charges do
    Enum.map(flush_charges(), fn {body, _key} -> {body["amount"], body["currency"]} end)
  end

  defp charges_until_cancelled(subscription, acc \\ [], runs_left \\ 10) do
    Repo.delete_all(Oban.Job)
    decline()
    assert {:ok, _} = dun(reload(subscription))
    acc = acc ++ charges()

    case reload(subscription) do
      %Subscription{status: "cancelled"} -> acc
      _ when runs_left > 1 -> charges_until_cancelled(subscription, acc, runs_left - 1)
    end
  end

  defp assert_days_from_now(%DateTime{} = at, days) do
    assert_in_delta DateTime.diff(at, DateTime.utc_now()), days * 86_400, 60
  end

  describe "pause_subscription/1" do
    test "pauses an active and a trialing subscription" do
      assert {:ok, %Subscription{status: "paused"}} =
               Billing.pause_subscription(subscription!())

      assert {:ok, %Subscription{status: "paused"}} =
               Billing.pause_subscription(subscription!(%{status: "trialing"}))
    end

    test "refuses anything else, so dunning is not switched off by a pause" do
      for status <- ~w(past_due cancelled paused) do
        subscription = subscription!(%{status: status})

        assert {:error, :subscription_not_pausable} = Billing.pause_subscription(subscription)
        assert reload(subscription).status == status
      end
    end

    test "decides on the stored row, not the caller's struct" do
      subscription = subscription!()
      stale = subscription

      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [status: "cancelled"]
      )

      assert {:error, :subscription_not_pausable} = Billing.pause_subscription(stale)
      assert reload(subscription).status == "cancelled"
    end
  end

  describe "resume_subscription/1" do
    test "resumes a paused subscription" do
      assert {:ok, %Subscription{status: "active"}} =
               Billing.resume_subscription(subscription!(%{status: "paused"}))
    end

    test "takes back a pending cancellation, which is what the detail page's button offers" do
      subscription = subscription!(%{cancel_at_period_end: true})

      assert {:ok, %Subscription{status: "active", cancel_at_period_end: false}} =
               Billing.resume_subscription(subscription)
    end

    test "taking back a cancellation leaves a trial a trial" do
      subscription = subscription!(%{status: "trialing", cancel_at_period_end: true})

      assert {:ok, %Subscription{status: "trialing", cancel_at_period_end: false}} =
               Billing.resume_subscription(subscription)
    end

    test "does not bring back a cancelled subscription without a payment" do
      subscription = subscription!(%{status: "cancelled"})

      assert {:error, :subscription_not_resumable} = Billing.resume_subscription(subscription)
      assert reload(subscription).status == "cancelled"
    end

    test "refuses an active or past due subscription with nothing to resume" do
      for status <- ~w(active past_due) do
        subscription = subscription!(%{status: status})

        assert {:error, :subscription_not_resumable} = Billing.resume_subscription(subscription)
      end
    end

    test "decides on the stored row, not the caller's struct" do
      subscription = subscription!(%{status: "paused"})

      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [status: "cancelled"]
      )

      assert {:error, :subscription_not_resumable} = Billing.resume_subscription(subscription)
      assert reload(subscription).status == "cancelled"
    end
  end

  describe "a subscription resumed long after its period ended" do
    # Paused for five months and resumed: the renewal used to step one month from the
    # old end, still in the past, so the next five daily runs charged five months.
    test "is charged once, and its next period ends ahead" do
      subscription =
        subscription!(%{status: "paused", current_period_end: in_seconds(-150 * 86_400)})

      assert {:ok, resumed} = Billing.resume_subscription(subscription)
      approve()

      assert {:ok, _} = renew(resumed)
      assert [_one_charge] = flush_charges()

      renewed = reload(subscription)
      assert renewed.status == "active"
      assert DateTime.compare(renewed.current_period_end, DateTime.utc_now()) == :gt
      # The first end ahead, not one interval past it: one month paid, one month given.
      assert DateTime.compare(renewed.current_period_end, in_seconds(32 * 86_400)) == :lt
    end
  end

  describe "a subscription resumed after its period ended while paused" do
    # Paid 1 Jan to 1 Feb, paused, resumed on 30 Mar: the old period's end stayed, so
    # the next run charged for it and stepped to 1 Apr, and the 1 Apr run charged
    # again, the first charge buying a day. Now the resume starts a period of no
    # length, and the next run charges one full interval from the resume date.
    test "starts a new period: one charge, and the next end one interval from now" do
      subscription =
        subscription!(%{status: "paused", current_period_end: in_seconds(-2 * 86_400)})

      assert {:ok, resumed} = Billing.resume_subscription(subscription)
      assert resumed.status == "active"
      assert DateTime.compare(resumed.current_period_end, resumed.current_period_start) == :eq
      assert abs(DateTime.diff(resumed.current_period_end, DateTime.utc_now())) < 60

      approve()
      assert {:ok, _} = renew(resumed)
      assert [_one_charge] = flush_charges()

      renewed = reload(subscription)
      today = Date.utc_today()
      # Next due a full interval after the charge, not at the old billing day.
      assert DateTime.to_date(renewed.current_period_end) == Date.shift(today, month: 1)
      assert DateTime.to_date(renewed.current_period_start) == today
    end

    test "resumed on the day before the old end would have come round, is still one charge" do
      # The 30 March case: the period 1 Feb to 1 Mar has passed, resumed, and the 1 Apr
      # end no longer exists to charge again a day later.
      subscription =
        subscription!(%{status: "paused", current_period_end: in_seconds(-29 * 86_400)})

      {:ok, resumed} = Billing.resume_subscription(subscription)
      approve()
      {:ok, _} = renew(resumed)
      assert [_one] = flush_charges()

      renewed = reload(subscription)
      assert DateTime.diff(renewed.current_period_end, DateTime.utc_now(), :day) >= 27
    end

    test "a resume before the old end keeps the period" do
      ends = in_seconds(10 * 86_400)
      subscription = subscription!(%{status: "paused", current_period_end: ends})

      assert {:ok, resumed} = Billing.resume_subscription(subscription)
      assert DateTime.compare(resumed.current_period_end, ends) == :eq
      assert Billing.resume_starts_new_period?(subscription) == false
    end

    test "with the old period's invoice still open is refused, so that interval is not billed twice" do
      subscription = subscription!(%{current_period_end: in_seconds(-2 * 86_400)})
      decline()
      capture_log(fn -> renew(subscription) end)
      flush_charges()

      # Paused by hand from past due, the shape a row reaches through the API.
      Repo.update!(Ecto.Changeset.change(reload(subscription), status: "paused"))

      assert {:error, :period_invoice_open} = Billing.resume_subscription(reload(subscription))
      assert reload(subscription).status == "paused"
    end

    test "with the old period's invoice paid keeps that period, which the payment covers" do
      ends = in_seconds(-2 * 86_400)
      subscription = subscription!(%{current_period_end: ends})
      decline()
      capture_log(fn -> renew(subscription) end)
      flush_charges()
      [invoice] = invoices(subscription)
      {:ok, _} = Billing.mark_invoice_paid(invoice)
      Repo.delete_all(Oban.Job)
      Repo.update!(Ecto.Changeset.change(reload(subscription), status: "paused"))

      assert {:ok, resumed} = Billing.resume_subscription(reload(subscription))
      assert DateTime.compare(resumed.current_period_end, ends) == :eq

      approve()
      assert {:ok, _} = renew(resumed)
      assert flush_charges() == []
      assert DateTime.compare(reload(subscription).current_period_end, DateTime.utc_now()) == :gt
    end

    test "a dunning job queued for the old period does nothing" do
      ends = in_seconds(-2 * 86_400)
      subscription = subscription!(%{status: "paused", current_period_end: ends})
      {:ok, _resumed} = Billing.resume_subscription(subscription)
      approve()

      assert :ok =
               SubscriptionDunningWorker.perform(%Oban.Job{
                 args: %{
                   "subscription_uuid" => subscription.uuid,
                   "period_end" => DateTime.to_iso8601(ends)
                 }
               })

      assert flush_charges() == []
    end

    test "a renewal that read the row before the resume charges nothing" do
      ends = in_seconds(-2 * 86_400)
      stale = subscription!(%{status: "active", current_period_end: ends})
      Repo.update!(Ecto.Changeset.change(stale, status: "paused"))
      {:ok, _resumed} = Billing.resume_subscription(reload(stale))
      approve()

      # What the renewal worker's run does with the row it read: its period is gone.
      assert {:ok, :skipped} =
               SubscriptionCharge.run(stale,
                 description: "Subscription renewal",
                 due?: fn locked ->
                   locked.status == "active" and
                     DateTime.compare(locked.current_period_end, ends) == :eq
                 end,
                 declined: fn _locked, reason -> {:declined, reason} end
               )

      assert flush_charges() == []
    end

    test "the Resume button says what the customer will be charged, and when" do
      subscription =
        subscription!(%{status: "paused", current_period_end: in_seconds(-2 * 86_400)})
        |> Repo.preload(:subscription_type)

      text =
        SubscriptionHelpers.resume_confirmation(subscription)

      assert text =~ "5.00 EUR"
      assert text =~ Date.to_iso8601(Date.shift(Date.utc_today(), month: 1))

      ahead = %{subscription | current_period_end: in_seconds(86_400)}

      assert SubscriptionHelpers.resume_confirmation(ahead) ==
               nil
    end
  end

  describe "SubscriptionCharge.next_end_ahead/3" do
    test "steps until the end is after today, and never stops in the past" do
      plan = %PhoenixKitBilling.SubscriptionType{interval: "month", interval_count: 1}

      assert SubscriptionCharge.next_end_ahead(plan, ~D[2026-01-15], ~D[2026-06-20]) ==
               ~D[2026-07-15]

      assert SubscriptionCharge.next_end_ahead(plan, ~D[2026-06-20], ~D[2026-06-20]) ==
               ~D[2026-07-20]
    end

    test "does not loop on a plan that does not move the date" do
      plan = %PhoenixKitBilling.SubscriptionType{interval: "day", interval_count: 0}
      assert SubscriptionCharge.next_end_ahead(plan, ~D[2026-01-15], ~D[2026-06-20])
    end
  end

  describe "a first payment" do
    defp start!(answer) do
      user = fixture_user()

      {:ok, type} =
        Billing.create_subscription_type(%{
          name: "Plan",
          slug: "plan-#{System.unique_integer([:positive])}",
          price: Decimal.new("5.00"),
          currency: "EUR"
        })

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

      answer.()

      result =
        Billing.create_subscription(user.uuid, %{
          subscription_type_uuid: type.uuid,
          payment_method_uuid: method.uuid,
          trial_days: 0
        })

      {result, Repo.one!(from(s in Subscription, where: s.user_uuid == ^user.uuid))}
    end

    test "that times out does not end the subscription: it is left past due for dunning" do
      {{result, subscription}, _log} =
        with_log(fn -> start!(fn -> stub(&Req.Test.transport_error(&1, :timeout)) end) end)

      assert {:error, {:first_charge_retrying, _}} = result
      assert subscription.status == "past_due"
      assert [%Invoice{status: "sent"}] = invoices(subscription)
      assert [_job] = dunning_jobs()
    end

    test "declined by the card still ends the subscription" do
      {result, subscription} = start!(&decline/0)

      assert {:error, :card_declined} = result
      assert subscription.status == "cancelled"
      assert dunning_jobs() == []
    end
  end

  describe "SubscriptionCharge.refusal?/1" do
    test "tells refusals from failures to get through" do
      assert SubscriptionCharge.refusal?(:card_declined)

      assert SubscriptionCharge.refusal?(%{
               "type" => "card_error",
               "code" => "insufficient_funds"
             })

      refute SubscriptionCharge.refusal?(%Req.TransportError{reason: :timeout})
      refute SubscriptionCharge.refusal?(:not_configured)
    end
  end
end
