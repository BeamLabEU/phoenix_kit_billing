defmodule PhoenixKitBilling.Workers.SubscriptionDunningWorker do
  @moduledoc """
  Oban worker for dunning (failed payment recovery).

  When a subscription payment fails, the subscription enters `past_due` status
  and this worker handles retry attempts during the grace period.

  ## Dunning Process

  1. Initial payment fails → subscription status = `past_due`
  2. Grace period starts (configurable, default 3 days)
  3. This worker retries payment at intervals, on the invoice of the period
     (see `SubscriptionCharge`), so the money reaches the ledger
  4. If payment succeeds → status = `active`
  5. If max attempts reached or grace period ends → status = `cancelled`, and the
     invoice is voided: nothing is owed for a period that was not given. Looked at
     before that:
     - a period whose invoice is paid (*Mark paid*, a late webhook), or was voided by
       a full refund with no other invoice of it standing, moves on with no charge,
       whatever the attempts or the grace period say. With no plan to move it by, a
       refunded one is dunned like any other; a paid one is not ended. Where that
       invoice is voided by hand or trashed meanwhile, the run charges as usual and
       does not count a decline;
     - a checkout of that invoice which was paid through, or cannot be asked about,
       keeps the subscription past due and flags the invoice for an admin instead
  6. A subscription set to cancel at the period end is not charged, and neither the
     cap nor the grace period ends it: the daily run does, on its date. It is looked at
     again every day until then, so a cancellation taken back is charged
     (`cancel_at_period_end`)

  A declined retry is a handled outcome, not a failed job. Returned as an error, Oban
  would retry it within seconds: each try counts, so one decline would use up every
  attempt and cancel the subscription in about a minute.

  ## Retry Schedule

  Default retry schedule (can be configured):
  - Attempt 1: Immediate (handled by RenewalWorker)
  - Attempt 2: 24 hours later
  - Attempt 3: 48 hours later (2 days)
  - Attempt 4: 72 hours later (3 days, grace period ends)

  ## Configuration

  ```elixir
  # Settings (stored in database)
  billing_subscription_grace_days: 3
  billing_dunning_max_attempts: 3
  ```

  ## Manual Trigger

  ```elixir
  %{subscription_uuid: "019145a1-0000-7000-8000-000000000001"}
  |> SubscriptionDunningWorker.new()
  |> Oban.insert()
  ```
  """

  use Oban.Worker,
    queue: :billing,
    max_attempts: 5,
    # Written out, without `:suspended`: an Oban schema before version 14 does not have
    # it, and there the insert of a job with the default states fails.
    unique: [
      period: 3600,
      keys: [:subscription_uuid, :period_end],
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription}
  alias PhoenixKitBilling.Workers.SubscriptionCharge

  require Logger

  import PhoenixKitBilling.LogBrief

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    subscription_uuid = Map.get(args, "subscription_uuid") || Map.get(args, "subscription_id")

    case get_subscription_with_preloads(subscription_uuid) do
      nil ->
        Logger.warning("Subscription #{subscription_uuid} not found for dunning")
        :ok

      subscription ->
        # Automatic retries belong to one period. Another retry may have settled
        # it already, and this job must not charge a later period.
        if is_nil(args["period_end"]) or
             args["period_end"] == DateTime.to_iso8601(subscription.current_period_end) do
          process_dunning(subscription)
        else
          :ok
        end
    end
  end

  # ============================================
  # Dunning Processing
  # ============================================

  defp process_dunning(%Subscription{status: "cancelled"}) do
    # Already cancelled, nothing to do
    :ok
  end

  defp process_dunning(%Subscription{status: status}) when status not in ["past_due"] do
    # Not in past_due status, skip
    :ok
  end

  defp process_dunning(%Subscription{} = subscription) do
    max_attempts = get_max_attempts()

    cond do
      # Paid some other way (bank transfer marked paid): the period moves on, whatever
      # the attempts or the grace period say. Nothing is charged for a paid invoice.
      SubscriptionCharge.period_settleable?(subscription) ->
        settle_paid_period(subscription)

      # A charge is in progress, or its process died: `SubscriptionCharge` waits for it
      # or hands it to an admin. Neither the cap nor the grace period ends it first.
      SubscriptionCharge.period_charge_started?(subscription) ->
        take_up_charge(subscription)

      # The last charge may have gone through: an admin checks the provider before
      # anything charges or ends this subscription - the attempts cap and the grace
      # period do not overrule the flag. No retry is queued here;
      # `confirm_no_payment_taken/1` queues one when the admin clears the flag.
      SubscriptionCharge.period_payment_uncertain?(subscription) ->
        wait_for_provider_check(subscription)

      # The customer paid something that waits for an admin (another currency, more than
      # was left): neither charge the card nor end the subscription over it. Asked again
      # tomorrow, when the admin may have dealt with it.
      SubscriptionCharge.period_payment_held?(subscription) ->
        wait_for_review(subscription)

      # Set to cancel: nothing is charged for a period the customer does not want. The
      # daily run ends it on its date; looked at again daily, in case that is taken back.
      Subscription.cancelling?(subscription) ->
        wait_for_period_end(subscription)

      # Cancel BEFORE attempting if this attempt would push us past the
      # configured cap. `renewal_attempts` is the number of completed
      # failed attempts so far; the next try would be attempt N+1.
      subscription.renewal_attempts + 1 > max_attempts ->
        Logger.info("Subscription #{subscription.uuid} exceeded max dunning attempts")
        end_dunning(subscription, "Max payment retry attempts exceeded")

      Subscription.grace_period_expired?(subscription) ->
        Logger.info("Subscription #{subscription.uuid} grace period expired")
        end_dunning(subscription, "Grace period expired")

      true ->
        attempt_payment_retry(subscription)
    end
  end

  # A checkout the customer may have paid, with nothing reported yet, goes to an admin
  # instead of ending the subscription.
  defp end_dunning(%Subscription{} = subscription, reason) do
    case SubscriptionCharge.ask_before_ending(subscription) do
      :end ->
        cancel_subscription(subscription, reason)

      {:ok, :payment_uncertain} = flagged ->
        flagged

      # Paid or gone meanwhile: the next run sees what it became.
      {:ok, :skipped} = skipped ->
        schedule_next_retry(subscription)
        skipped
    end
  end

  # Charges nothing. A mark gone by now is a charge that has ended, maybe in a decline:
  # the next try is the next one in line, not one in a minute on the same card, and it
  # looks at the cap and the grace period again.
  defp take_up_charge(%Subscription{} = subscription) do
    taken_up =
      case SubscriptionCharge.current_period_invoice(subscription) do
        %Invoice{} = invoice -> SubscriptionCharge.take_up_charge(invoice)
        nil -> :none
      end

    case taken_up do
      :charge_in_progress ->
        {:snooze, 600}

      # Stripe is asked again with the request on the invoice, before the attempts cap
      # and the grace period are looked at: the money may already be there.
      :resend ->
        retry_charge(subscription)

      :interrupted ->
        {:ok, :payment_uncertain}

      # Paid while this waited for the charge: the period moves now.
      :none ->
        if SubscriptionCharge.period_settleable?(subscription) do
          settle_paid_period(subscription)
        else
          schedule_next_retry(subscription)
          {:ok, :charge_ended}
        end
    end
  end

  # No card to charge, but the period may be paid already: an invoice paid by bank
  # transfer and marked paid. `SubscriptionCharge.run/2` finds that invoice paid and
  # moves the subscription on without a charge. Unpaid, it asks for a charge, gets
  # `:no_payment_method`, and this waits for the next day as before: no attempt is
  # counted, so a subscriber paying by invoice has the whole grace period.
  # A card added since the initial read is charged under the lock; its outcome must
  # use the normal decline accounting and charged-not-recorded handling.
  defp attempt_payment_retry(%Subscription{payment_method: nil} = subscription) do
    retry_charge(subscription, fn
      locked, :no_payment_method ->
        Logger.warning("Subscription #{locked.uuid} has no payment method for retry")
        # Still schedule next retry in case user adds payment method
        schedule_next_retry(locked)
        {:ok, :no_payment_method}

      locked, reason ->
        handle_decline(locked, reason)
    end)
  end

  defp attempt_payment_retry(%Subscription{} = subscription) do
    pm = subscription.payment_method

    if PaymentMethod.usable?(pm) do
      Logger.info(
        "Attempting payment retry ##{subscription.renewal_attempts + 1} for subscription #{subscription.uuid}"
      )

      retry_charge(subscription)
    else
      Logger.warning(
        "Payment method not usable for subscription #{subscription.uuid}: #{inspect(pm.status)}"
      )

      schedule_next_retry(subscription)
      {:ok, :payment_method_not_usable}
    end
  end

  defp wait_for_review(%Subscription{} = subscription) do
    Logger.info(
      "Subscription #{subscription.uuid} has a payment waiting for an admin: no retry today"
    )

    schedule_next_retry(subscription)
    {:ok, :payment_under_review}
  end

  defp wait_for_period_end(%Subscription{} = subscription) do
    Logger.info("Subscription #{subscription.uuid} is set to cancel: not charged")
    schedule_next_retry(subscription)
    {:ok, :cancelling}
  end

  defp wait_for_provider_check(%Subscription{} = subscription) do
    Logger.info(
      "Subscription #{subscription.uuid} has a charge that may have gone through: " <>
        "no dunning until an admin checked the provider"
    )

    {:ok, :payment_uncertain}
  end

  # Paid (or closed by a full refund) when looked at, so under the locks
  # `SubscriptionCharge` moves the period on without a charge. An invoice voided by hand
  # or trashed in between makes it a retry like any other, except that a decline is not
  # counted: the attempts cap is for a card that keeps being refused, and this
  # subscriber had paid.
  defp settle_paid_period(%Subscription{} = subscription) do
    retry_charge(subscription, fn locked, reason ->
      Logger.warning("Subscription #{locked.uuid} period is no longer paid: #{brief(reason)}")

      schedule_next_retry(locked)
      {:ok, {:declined, reason}}
    end)
  end

  defp retry_charge(%Subscription{} = subscription, declined \\ &handle_decline/2) do
    result =
      SubscriptionCharge.run(subscription,
        description: "Subscription renewal (dunning retry)",
        due?: fn locked ->
          Subscription.past_due?(locked) and
            DateTime.compare(locked.current_period_end, subscription.current_period_end) == :eq and
            to_be_run?(locked)
        end,
        declined: declined
      )

    case result do
      {:ok, %Subscription{status: "active"}} = paid ->
        Logger.info("Dunning payment successful for subscription #{subscription.uuid}")
        paid

      # The money was taken: nothing more is scheduled, and the job is not failed, or
      # either would charge it again.
      {:error, {:charged_not_recorded, _reason} = outcome} ->
        {:ok, outcome}

      {:ok, :charge_in_progress} ->
        {:snooze, 600}

      # Held since it was looked at.
      {:ok, :payment_under_review} ->
        wait_for_review(subscription)

      # The open checkout could not be closed: nothing was charged, so no attempt is
      # counted. Asked again tomorrow (`CheckoutClosing.before_charge/1` bounds it).
      {:ok, :checkout_open} ->
        schedule_next_retry(subscription)
        {:ok, :checkout_open}

      # Nothing charged: paid or gone meanwhile, a webhook overtook what the provider
      # had just answered, or the invoice became chargeable with no mark made for it
      # (`SubscriptionCharge`). The next run sees what it became.
      {:ok, :skipped} ->
        schedule_next_retry(subscription)
        {:ok, :skipped}

      other ->
        other
    end
  end

  # Cancelled since it was read: nothing to charge. A period already paid still moves on.
  defp to_be_run?(%Subscription{} = locked) do
    not Subscription.cancelling?(locked) or SubscriptionCharge.period_paid?(locked)
  end

  # The retry may have gone through (a provider without idempotency keys): counted,
  # and no next retry, which would charge again. An admin checks the provider first.
  defp handle_decline(%Subscription{} = subscription, {:payment_uncertain, _} = reason) do
    Logger.warning(
      "Dunning retry for subscription #{subscription.uuid} may have been charged: " <>
        "#{brief(reason)}. No further retry until an admin checked the provider."
    )

    update_retry_count(subscription)
    {:ok, {:payment_uncertain, reason}}
  end

  defp handle_decline(%Subscription{} = subscription, reason) do
    Logger.warning(
      "Dunning payment failed for subscription #{subscription.uuid}: #{brief(reason)}"
    )

    update_retry_count(subscription)
    schedule_next_retry(subscription)
    {:ok, {:declined, reason}}
  end

  defp update_retry_count(%Subscription{} = subscription) do
    subscription
    |> Ecto.Changeset.change(%{
      renewal_attempts: subscription.renewal_attempts + 1,
      last_renewal_attempt_at: UtilsDate.utc_now()
    })
    |> RepoHelper.repo().update()
  end

  defp cancel_subscription(%Subscription{} = subscription, reason) do
    Logger.info("Cancelling subscription #{subscription.uuid}: #{reason}")
    SubscriptionCharge.end_subscription(subscription, reason)
  end

  # Unconditional: `process_dunning/1` decides at the next run whether that is another
  # try or the end. Stopping here on the last attempt left the subscription past due
  # for good, and `active?/1` counts that as in service.
  #
  # Only a job that is still to run keeps the slot, and keeps it however long it has
  # waited (the worker's own period is an hour), so a second next day is not queued
  # beside it.
  # Not `:executing`: a retry queued to run at once (the period's invoice paid, a wait
  # ended) schedules the next day while it is still executing, would conflict with
  # itself, and leave the subscription past due with nothing queued.
  # Not `:completed`: the job that flagged the invoice finished within the hour before
  # `checkout.session.expired` or "no payment was taken", and would do the same.
  defp schedule_next_retry(%Subscription{} = subscription) do
    states = [:available, :scheduled, :retryable]

    %{
      subscription_uuid: subscription.uuid,
      period_end: DateTime.to_iso8601(subscription.current_period_end)
    }
    |> __MODULE__.new(schedule_in: 86_400, unique: [period: :infinity, states: states])
    |> Oban.insert()
    |> case do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Subscription #{subscription.uuid} has no dunning retry queued: #{inspect(reason)}"
        )
    end
  end

  # ============================================
  # Queries & Helpers
  # ============================================

  defp get_subscription_with_preloads(uuid) when is_binary(uuid) do
    import Ecto.Query

    from(s in Subscription,
      where: s.uuid == ^uuid,
      preload: [:subscription_type, :payment_method]
    )
    |> RepoHelper.repo().one()
  end

  # Only compared with the attempts made, so any integer will do.
  defp get_max_attempts do
    Settings.get_integer_setting("billing_dunning_max_attempts", 3)
  end
end
