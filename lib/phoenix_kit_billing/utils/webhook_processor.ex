defmodule PhoenixKitBilling.WebhookProcessor do
  @moduledoc """
  Processes normalized webhook events from payment providers.

  This module handles the business logic for webhook events after they've
  been verified and normalized by the provider modules. It ensures:

  - **Idempotency**: Events are tracked by event_id to prevent double-processing
  - **Error handling**: Failed events are logged with retry counts
  - **Business logic**: Invoices are marked paid, receipts generated, etc.

  ## Event Types

  - `checkout.completed` - Checkout session completed (payment succeeded)
  - `checkout.expired` - Checkout session expired
  - `payment.succeeded` - Direct payment succeeded (for saved cards)
  - `payment.failed` - Payment failed
  - `refund.created` - Refund was processed
  - `setup.completed` - Setup session completed (card saved)

  ## Usage

      # Called by BillingWebhookController
      WebhookProcessor.process(normalized_event)
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitBilling, as: Billing

  alias PhoenixKitBilling.{
    Activity,
    Invoice,
    Notifications,
    PaymentMethod,
    Providers,
    Transaction,
    WebhookEvent
  }

  alias PhoenixKitBilling.Providers.MinorUnits

  require Logger

  import PhoenixKitBilling.LogBrief

  @doc """
  Processes a normalized webhook event.

  Checks for idempotency, processes the event, and logs the result.

  ## Returns

  - `{:ok, result}` - Event processed successfully
  - `{:error, :duplicate_event}` - Event already processed
  - `{:error, reason}` - Processing failed
  """
  @spec process(map()) :: {:ok, any()} | {:error, atom() | term()}
  def process(%{event_id: _event_id, provider: _provider, type: _type} = event) do
    case upsert_webhook_event(event) do
      {:new, webhook_event} ->
        run_and_mark(webhook_event, event)

      {:retry, webhook_event} ->
        Logger.info(
          "Retrying previously-failed webhook event " <>
            "#{webhook_event.provider}/#{webhook_event.event_id} " <>
            "(prior attempts: #{webhook_event.retry_count})"
        )

        run_and_mark(webhook_event, event)

      {:already_processed, _webhook_event} ->
        {:error, :duplicate_event}

      {:max_retries, webhook_event} ->
        Logger.error(
          "Webhook event #{webhook_event.provider}/#{webhook_event.event_id} " <>
            "exceeded the retry limit (#{webhook_event.retry_count} attempts); not reprocessing."
        )

        {:error, :max_retries_exceeded}

      {:error, reason} ->
        Logger.error("Failed to log webhook event before processing: #{brief(reason)}")
        {:error, :event_log_failed}
    end
  rescue
    e ->
      Logger.error("Webhook processing error: #{brief(e)}\n" <> frames(__STACKTRACE__))

      {:error, :processing_error}
  end

  # The stack without the arguments: a frame can hold the event, and so does an
  # exception's message.
  defp frames(stacktrace) do
    stacktrace
    |> Enum.map(fn
      {module, function, args, location} when is_list(args) ->
        {module, function, length(args), location}

      frame ->
        frame
    end)
    |> Exception.format_stacktrace()
  end

  defp run_and_mark(webhook_event, event) do
    result = process_event(event)
    mark_event_processed(webhook_event, result)
    result
  end

  # ===========================================
  # Event Handlers
  # ===========================================

  defp process_event(%{type: "checkout.completed", provider: provider, data: data} = event) do
    Logger.info("Processing checkout.completed: #{log_ids(data)}")

    case data do
      # A delayed payment method completes the session unpaid: the money is
      # booked when its async_payment_succeeded event says it arrived.
      %{mode: "payment", invoice_uuid: invoice_uuid, payment_status: status}
      when not is_nil(invoice_uuid) and is_binary(status) and
             status not in ["paid", "no_payment_required"] ->
        Logger.info(
          "Checkout session #{inspect(data[:session_id])} completed with payment_status " <>
            "#{code(status)}; waiting for the payment to settle"
        )

        {:ok, :awaiting_payment}

      %{mode: "payment", invoice_uuid: invoice_uuid} when not is_nil(invoice_uuid) ->
        # One-time payment for invoice
        process_invoice_payment(invoice_uuid, Map.put(data, :provider, provider), event.event_id)

      %{mode: "setup", user_uuid: user_uuid} when not is_nil(user_uuid) ->
        # Setup session - card saved
        process_setup_completed(data)

      _ ->
        Logger.warning("Unhandled checkout.completed mode: #{log_ids(data)}")
        {:ok, :ignored}
    end
  end

  defp process_event(%{type: "checkout.expired", provider: provider, data: data}) do
    Logger.info("Checkout session expired: #{inspect(data[:session_id])}")
    # The invoice's recorded session is marked closed, so a void does not try to
    # close it and a customer is not sent to it again. An invoice that waited for an
    # admin only because nobody could say what became of it waits no longer.
    case Billing.checkout_session_expired(data[:invoice_uuid], data[:session_id]) do
      {:lifted, before, settled} -> log_flag_lifted(before, settled, provider)
      :ok -> :ok
    end

    {:ok, :expired}
  end

  defp process_event(%{type: "payment.succeeded", provider: provider, data: data} = event) do
    Logger.info("Processing payment.succeeded: #{log_ids(data)}")

    case data do
      %{invoice_uuid: invoice_uuid} when not is_nil(invoice_uuid) ->
        # Payment for invoice (e.g., subscription renewal)
        process_invoice_payment(invoice_uuid, Map.put(data, :provider, provider), event.event_id)

      _ ->
        Logger.warning("Payment succeeded without invoice_uuid: #{log_ids(data)}")
        {:ok, :ignored}
    end
  end

  defp process_event(%{type: "payment.failed", data: data}) do
    Logger.warning("Payment failed: #{log_ids(data)}")

    case data do
      %{invoice_uuid: invoice_uuid} when not is_nil(invoice_uuid) ->
        # Update invoice/subscription status
        process_payment_failure(invoice_uuid, data)

      _ ->
        {:ok, :ignored}
    end
  end

  defp process_event(%{type: "refund.created", provider: provider, data: data}) do
    Logger.info("Processing refund.created: #{log_ids(data)}")
    # Record refund transaction
    process_refund(Map.put(data, :provider, to_string(provider)))
  end

  defp process_event(%{type: "refund.failed", provider: provider, data: data}) do
    process_refund_failure(Map.put(data, :provider, to_string(provider)))
  end

  defp process_event(%{type: "setup.completed", data: data}) do
    Logger.info("Processing setup.completed: #{log_ids(data)}")
    # Save payment method for user
    process_setup_completed(data)
  end

  defp process_event(%{type: type}) do
    Logger.debug("Unhandled webhook event type: #{type}")
    {:ok, :unhandled}
  end

  # ===========================================
  # Business Logic
  # ===========================================

  defp process_invoice_payment(invoice_uuid, data, event_id) do
    invoice_uuid = parse_id(invoice_uuid)

    with {:ok, invoice} <- get_invoice(invoice_uuid),
         :ok <- validate_invoice_status(invoice),
         :ok <- validate_payment_currency(invoice, data) do
      # Determine amount from event data
      amount = calculate_payment_amount(invoice, data)

      # Record the payment
      payment_attrs = %{
        amount: amount,
        payment_method: to_string(data[:provider] || "stripe"),
        description: "Online payment via #{data[:provider] || "Stripe"}",
        provider_transaction_id: data[:charge_id] || data[:payment_intent_id],
        provider_data: data
      }

      # Pass nil for admin_user - system/webhook initiated payment
      #
      # `record_payment/3` returns the recorded `%Transaction{}`, NOT the
      # invoice - and a transaction has no `:status`, so reading one raised
      # KeyError on the success path. Until provider payments started
      # inserting at all this branch was never reached, which is why the
      # mismatch went unnoticed: the payment committed, the webhook 500'd,
      # and the provider retried a charge that had already been recorded.
      case Billing.record_payment(invoice, payment_attrs, nil) do
        {:ok, %Transaction{}} ->
          updated_invoice = Billing.get_invoice!(invoice.uuid)
          Logger.info("Payment recorded for invoice #{updated_invoice.invoice_number}")

          # Generate receipt if fully paid
          if updated_invoice.status == "paid" do
            maybe_generate_and_send_receipt(updated_invoice)
          end

          _ = Notifications.payment_received(updated_invoice, amount)
          _ = warn_if_subscription_ended(updated_invoice)

          {:ok, updated_invoice}

        # A void committed between the status check above and the lock
        # `record_payment/3` takes: the same case as a void seen up front.
        {:error, :not_payable} ->
          case Billing.get_invoice(invoice.uuid) do
            %Invoice{status: "void"} = voided ->
              payment_on_void_invoice(voided, data, event_id)

            %Invoice{status: "paid"} = paid ->
              payment_on_paid_invoice(paid, data, event_id)

            _ ->
              payment_not_recorded(invoice, invoice_uuid, :not_payable)
          end

        {:error, :exceeds_remaining} ->
          payment_exceeds_remaining(invoice, data, event_id)

        {:error, reason} ->
          payment_not_recorded(invoice, invoice_uuid, reason)
      end
    else
      {:error, :invoice_not_found} ->
        Logger.warning("Invoice not found for webhook: #{invoice_uuid}")
        {:error, :invoice_not_found}

      # The same payment told again (another event for it, or a replay) is on the
      # ledger. Anything else is a second payment the customer made: it is not
      # booked, and an admin has to refund it.
      {:error, {:already_paid, invoice}} ->
        payment_on_paid_invoice(invoice, data, event_id)

      # Booked, the invoice would read paid in its own currency for money taken in
      # another. Held for an admin instead; answered as handled, as a redelivery
      # cannot change the currency.
      {:error, {:currency_mismatch, invoice}} ->
        hold_payment(invoice, data, event_id, "currency_mismatch")

      # The customer was charged for an invoice that was voided meanwhile.
      # Recording it would put money on a void document, and failing the event
      # would have the provider retry it to the limit with the charge visible
      # only in a log line. So: nothing is booked, the charge is kept on the
      # invoice's void trail, the event is answered as handled, and the
      # operators get the one thing only they can act on - the charge needs
      # refunding at the provider.
      {:error, {:invoice_void, invoice}} ->
        payment_on_void_invoice(invoice, data, event_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A worker recording this very charge holds the invoice's lock: the event read the
  # invoice as unpaid, waited, and found nothing left to pay. When that was this very
  # charge, it is on the ledger now; when it was another one, the customer paid
  # twice. More than is left on an invoice still open is held as well: a
  # redelivery would be refused the same way.
  defp payment_exceeds_remaining(invoice, data, event_id) do
    case Billing.get_invoice(invoice.uuid) do
      %Invoice{status: "paid"} = paid -> payment_on_paid_invoice(paid, data, event_id)
      %Invoice{} = current -> hold_payment(current, data, event_id, "exceeds_remaining")
      nil -> {:error, :invoice_not_found}
    end
  end

  # Without a charge id nothing tells this payment from the one on the ledger.
  defp payment_on_paid_invoice(invoice, data, event_id) do
    if data[:charge_id] || data[:payment_intent_id] do
      hold_payment(invoice, data, event_id, "second_payment")
    else
      Logger.warning(
        "Payment event #{inspect(event_id)} for paid invoice #{invoice.invoice_number} " <>
          "names no charge; taken as the payment already booked"
      )

      {:ok, :already_paid}
    end
  end

  @held_reasons %{
    "currency_mismatch" => :currency_mismatch,
    "second_payment" => :second_payment,
    "exceeds_remaining" => :exceeds_remaining
  }

  # Not booked: kept on the invoice's unbooked_payments trail, with an admin alert.
  # Ids only in the log and on the trail.
  defp hold_payment(invoice, data, event_id, reason) do
    {amount, source} = payment_amount(invoice, data)

    charge = %{
      provider: data[:provider] || "stripe",
      charge_id: data[:charge_id] || data[:payment_intent_id],
      payment_intent_id: data[:payment_intent_id],
      amount: amount,
      amount_inferred: source == :inferred,
      amount_minor: reported_minor_amount(data),
      currency: data[:currency] || invoice.currency,
      event_id: event_id,
      # The checkout it was paid through, when it was: nothing left to close there.
      session_id: data[:session_id]
    }

    case Billing.record_unbooked_payment(invoice, charge, reason) do
      # The same payment again (or, for a second payment, the one on the ledger).
      {:ok, :already_recorded} ->
        if reason == "second_payment", do: {:ok, :already_paid}, else: {:ok, :payment_held}

      {:ok, _invoice} ->
        Logger.error(
          "Payment for invoice #{invoice.invoice_number} (#{invoice.uuid}) not booked " <>
            "(#{reason}): #{Decimal.to_string(charge.amount)} " <>
            "#{code(charge.currency)}, charge #{inspect(charge.charge_id)}, event #{inspect(event_id)}"
        )

        _ = Notifications.payment_failed(invoice, Map.fetch!(@held_reasons, reason))
        {:ok, :payment_held}

      {:error, reason} ->
        # Not marked handled: the redelivery gets another go at keeping the trace.
        Logger.error("Could not keep the payment on invoice #{invoice.uuid}: #{brief(reason)}")
        {:error, reason}
    end
  end

  defp reported_minor_amount(data) do
    Enum.find([data[:amount_total], data[:amount]], &is_integer/1)
  end

  defp payment_not_recorded(invoice, invoice_uuid, reason) do
    report_payment_not_recorded(invoice, invoice_uuid, reason)
  end

  defp report_payment_not_recorded(invoice, invoice_uuid, reason) do
    Logger.error("Failed to record payment for invoice #{invoice_uuid}: #{brief(reason)}")
    _ = Notifications.payment_failed(invoice, reason)
    {:error, reason}
  end

  @log_id_keys [
    :mode,
    :payment_status,
    :session_id,
    :payment_intent_id,
    :charge_id,
    :refund_id,
    :setup_intent_id,
    :invoice_uuid,
    :provider_payment_method_id,
    :error_code
  ]
  # The ones that are codes a provider sent; the others are ids.
  @log_code_keys [:mode, :payment_status, :error_code]

  # A normalized payload carries the customer's email (Stripe's checkout
  # session does): the log gets the ids only.
  defp log_ids(data) when is_map(data) do
    data
    |> Map.take(@log_id_keys)
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Enum.map(fn
      {key, value} when key in @log_code_keys -> {key, code(value)}
      id -> id
    end)
    |> inspect()
  end

  defp log_ids(_data), do: "%{}"

  # Ids only in the log and on the trail: the provider payload can carry the
  # customer's email.
  defp payment_on_void_invoice(invoice, data, event_id) do
    {amount, source} = payment_amount(invoice, data)

    charge = %{
      provider: data[:provider] || "stripe",
      charge_id: data[:charge_id] || data[:payment_intent_id],
      payment_intent_id: data[:payment_intent_id],
      amount: amount,
      # The operator refunds by this number: say when the event did not carry it.
      amount_inferred: source == :inferred,
      # The webhook's own currency when it names one: it is what was charged.
      currency: data[:currency] || invoice.currency,
      event_id: event_id
    }

    case Billing.record_payment_after_void(invoice, charge) do
      # Nothing new to tell: the same charge is already on the trail or the ledger.
      {:ok, :already_recorded} ->
        {:ok, :invoice_void}

      {:ok, _invoice} ->
        Logger.error(
          "Payment received for void invoice #{invoice.invoice_number} (#{invoice.uuid}); " <>
            "not recorded - refund it at the provider: charge #{inspect(charge.charge_id)}, " <>
            "event #{inspect(event_id)}"
        )

        _ = Notifications.payment_failed(invoice, :invoice_void)
        {:ok, :invoice_void}

      {:error, reason} ->
        # Not marked handled: the retry gets another go at keeping the trace.
        Logger.error(
          "Could not keep the charge on void invoice #{invoice.uuid}: #{brief(reason)}"
        )

        {:error, reason}
    end
  end

  # The money is recorded as it came, but it is for a period that was not given: an
  # ended subscription's invoice stays open only while a charge of it may have gone
  # through, or an operator left it.
  defp warn_if_subscription_ended(%Invoice{subscription_uuid: uuid} = invoice)
       when is_binary(uuid) do
    case Billing.get_subscription(uuid) do
      %{status: "cancelled"} -> Notifications.payment_failed(invoice, :subscription_ended)
      _ -> :ok
    end
  end

  defp warn_if_subscription_ended(_invoice), do: :ok

  # Receipt generation/sending is best-effort after a successful payment:
  # the payment itself already succeeded, so a receipt failure must not fail
  # the webhook. We log non-`:ok` results rather than discarding them.
  #
  # `generate_receipt/1` stamps `receipt_number` onto the *returned* struct, so
  # we must send from that struct — `send_receipt/2` rejects an invoice whose
  # `receipt_number` is still nil with `{:error, :receipt_not_generated}`.
  # `record_payment/3` already stamps the receipt number on the payment that
  # settles the invoice, so there is usually nothing left to generate.
  defp maybe_generate_and_send_receipt(%Invoice{receipt_number: number} = invoice)
       when is_binary(number) and number != "" do
    send_receipt(invoice)
  end

  defp maybe_generate_and_send_receipt(invoice) do
    case Billing.generate_receipt(invoice) do
      {:ok, invoice_with_receipt} ->
        send_receipt(invoice_with_receipt)

      other ->
        Logger.warning(
          "Receipt generation skipped for #{invoice.invoice_number}: #{inspect(other)}"
        )
    end
  end

  defp send_receipt(invoice) do
    case Billing.send_receipt(invoice, []) do
      {:ok, _updated_invoice, {:error, email_reason}} ->
        Logger.warning(
          "Receipt saved for #{invoice.invoice_number} but its email was not sent: " <>
            "#{inspect(email_reason)}"
        )

      {:ok, _updated_invoice, _email_result} ->
        :ok

      other ->
        Logger.warning("Receipt send skipped for #{invoice.invoice_number}: #{inspect(other)}")
    end
  end

  defp process_payment_failure(invoice_uuid, data) do
    invoice_uuid = parse_id(invoice_uuid)

    # Log the failure for dunning/retry logic
    Logger.warning("Payment failed for invoice #{invoice_uuid}: #{code(data[:error_code])}")

    # A Checkout session whose delayed payment failed is over: left open on the
    # invoice, it would be offered to the customer again, and would keep the invoice
    # from being voided until it expires. Only that event names its session.
    Billing.mark_checkout_session_closed(invoice_uuid, data[:session_id], "payment_failed")

    # If this invoice is tied to a subscription, update subscription status
    # This will be handled by the subscription renewal worker

    {:ok, :logged}
  end

  defp process_refund(data) do
    with {:ok, payment_ids} <- refund_payment_ids(data),
         {:ok, original_tx} <- find_payment_transaction(payment_ids, data.provider),
         {:ok, invoice} <- get_invoice(original_tx.invoice_uuid) do
      refund_attrs = %{
        payment_method: original_tx.payment_method,
        description: refund_description(data),
        provider_transaction_id: refund_id(data),
        provider_data: data
      }

      result =
        Billing.record_provider_refund(invoice, refund_attrs, fn locked ->
          with :ok <- ensure_refund_not_recorded(locked, data),
               {:ok, amount} <- refund_amount(data, locked, original_tx, payment_ids),
               :ok <- claim_recorded_only_refund(locked, data, amount) do
            {:ok, amount}
          end
        end)

      case result do
        {:ok, transaction} ->
          Logger.info(
            "Refund recorded for invoice #{invoice.invoice_number}: " <>
              "#{Decimal.to_string(transaction.amount)} #{transaction.currency}"
          )

          {:ok, transaction}

        {:error, :exceeds_paid_amount} ->
          refund_exceeds_paid_amount(invoice, data)

        {:error, reason} when reason in [:already_recorded, :already_refunded] ->
          {:ok, reason}

        {:error, {:recorded_only, row_uuid}} ->
          claim_row(row_uuid, refund_id(data), data)
          {:ok, :already_recorded}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :no_charge_id} ->
        Logger.warning("Refund webhook missing charge_id: #{log_ids(data)}")
        {:ok, :ignored}

      # Acknowledged, not retried: on a Stripe account shared with other sites
      # most of these are their refunds, and failing the event would only
      # turn each one into failed deliveries and error logs for a payment that
      # is not ours. The `:unmatched_refund` result leaves a note on the
      # stored event (see `mark_event_processed/2`) so the miss can be found
      # later.
      {:error, :transaction_not_found} ->
        Logger.error(
          "Refund webhook matches no recorded payment, so it was NOT applied: " <>
            "charge #{inspect(data[:charge_id])}, " <>
            "payment intent #{inspect(data[:payment_intent_id])}, " <>
            "refund #{inspect(data[:refund_id])}. If the payment belongs to this " <>
            "shop, reconcile it by hand; a payment taken by another site on the " <>
            "same account lands here too."
        )

        {:ok, :unmatched_refund}

      {:error, :invoice_not_found} ->
        Logger.warning("Refund webhook's original transaction has no matching invoice")
        {:ok, :ignored}
    end
  end

  # A running total is cut down to what the ledger lacks (`unrecorded_refund/4`),
  # so a duplicate never reaches `record_refund/3`: exceeding what the invoice
  # has been paid means the ledger and the provider disagree (a refund booked against
  # another payment, an amount edited by hand). Fail the event so a redelivery
  # can reconcile it once the ledger is corrected.
  #
  # A provider that reports one refund at a time has no running total to
  # reconcile: a refund that does not fit there is a duplicate or one already
  # applied, as it always was.
  defp refund_exceeds_paid_amount(invoice, %{amount_refunded_total: total} = data)
       when is_integer(total) do
    Logger.error(
      "Refund webhook cannot be applied to invoice #{invoice.invoice_number}: " <>
        "#{data[:provider]} reports #{total} (minor units) refunded on charge " <>
        "#{inspect(data[:charge_id])} (payment intent #{inspect(data[:payment_intent_id])}), " <>
        "more than the #{Decimal.to_string(invoice.paid_amount)} #{invoice.currency} the " <>
        "invoice still holds after the refunds already in the ledger. The ledger and the " <>
        "provider disagree; the event is failed so the provider can redeliver it."
    )

    {:error, :refund_exceeds_paid_amount}
  end

  defp refund_exceeds_paid_amount(invoice, _data) do
    Logger.warning(
      "Refund webhook amount exceeds paid_amount for invoice #{invoice.invoice_number}; " <>
        "ignoring as a duplicate or partial-already-applied refund."
    )

    {:ok, :already_refunded}
  end

  # The refund never reached the customer: its ledger row is put back on the
  # invoice (`Billing.reverse_failed_refund/2`) - paid_amount up again, the void
  # this refund caused undone, the invoice flagged for the admin. The row is found
  # by the refund's id, else (a refund the webhook booked, without its id) by the
  # charge and the amount when exactly one row fits. A redelivery changes nothing.
  defp process_refund_failure(%{refund_id: refund_id} = data) when is_binary(refund_id) do
    case failed_refund_rows(data) do
      # Delivered again after it was put back through the charge and amount (the
      # reversal carries the refund's id; the refund row does not).
      [] ->
        if failure_already_reversed?(data),
          do: {:ok, :refund_failed},
          else: unmatched_failure(data)

      # A reconciliation that could not run fails the event, so that the provider's
      # redelivery tries it again (the put-back itself is not repeated).
      rows ->
        rows
        |> Enum.map(&reverse_failed_refund(&1, data))
        |> Enum.find(:ok, &match?({:error, _}, &1))
        |> case do
          :ok -> {:ok, :refund_failed}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp process_refund_failure(_data), do: {:ok, :ignored}

  # A provider with a running total (Stripe, EveryPay) is asked what it has refunded
  # on the payment now, and the ledger is booked to match: a replacement refund
  # reported before this failure was skipped then (the failed refund still counted),
  # and no further event would book it. Whatever the ledger already holds is not
  # booked again (the running-total rule of `process_refund/1`).
  defp reconcile_after_failure(row, data) do
    data_ids = [data[:charge_id], data[:payment_intent_id]]

    row_ids = [
      (row.provider_data || %{})["charge_id"],
      (row.provider_data || %{})["payment_intent_id"]
    ]

    ids = (data_ids ++ row_ids) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    with [_ | _] <- ids,
         {:ok, payment} <- find_payment_transaction(ids, data.provider),
         {:ok, %{amount_refunded_total: total, currency: currency}} <-
           Providers.refunded_total(data.provider, payment.provider_transaction_id) do
      reconcile_result(
        process_refund(%{
          provider: data.provider,
          charge_id: data[:charge_id] || (row.provider_data || %{})["charge_id"],
          payment_intent_id:
            data[:payment_intent_id] || (row.provider_data || %{})["payment_intent_id"],
          refund_id: nil,
          amount_refunded_total: total,
          currency: currency,
          description: "Reconciled with #{data.provider} after a failed refund"
        })
      )
    else
      # A provider with no running total; or no payment to read it for.
      {:error, :not_supported} ->
        :ok

      [] ->
        :ok

      {:error, :transaction_not_found} ->
        :ok

      other ->
        Logger.warning(
          "#{data.provider} refund #{data.refund_id} failed and was put back; the payment's " <>
            "refunded total could not be read back to check the ledger (the event is failed " <>
            "for a redelivery): #{brief(other)}"
        )

        {:error, :refunded_total_unavailable}
    end
  end

  defp reconcile_result({:ok, _}), do: :ok
  defp reconcile_result({:error, reason}), do: {:error, reason}

  defp failure_already_reversed?(data) do
    repo().exists?(
      from(t in Transaction,
        where:
          t.amount > 0 and t.payment_method == ^data.provider and
            fragment("?->>'source'", t.provider_data) == "refund_failed" and
            fragment("?->>'refund_id'", t.provider_data) == ^data.refund_id
      )
    )
  end

  defp unmatched_failure(%{refund_id: refund_id} = data) do
    Logger.error(
      "#{data.provider} refund #{refund_id} #{code(data[:status])} " <>
        "(#{code(data[:failure_reason])}): the customer did not get the money back, " <>
        "and no ledger row matches it (by refund id, or by charge and amount). " <>
        "Reconcile it by hand."
    )

    {:ok, :unmatched_refund}
  end

  # No LiveView is involved: the provider reported it. The audit rows have no actor.
  defp log_flag_lifted(%{uuid: uuid, invoice_number: number} = before, settled, provider) do
    Logger.info(
      "Invoice #{number}: the provider reports its checkout session expired unpaid, so " <>
        "nothing waits for it any more"
    )

    Activity.log("billing.checkout_flag_lifted",
      actor_uuid: nil,
      resource_type: "invoice",
      resource_uuid: uuid,
      metadata: %{"invoice_number" => number, "provider" => to_string(provider)}
    )

    if before.status != "void" and settled.status == "void" do
      Activity.log("billing.invoice_voided",
        actor_uuid: nil,
        resource_type: "invoice",
        resource_uuid: uuid,
        metadata: %{"invoice_number" => number, "status" => settled.status}
      )
    end
  end

  defp reverse_failed_refund(row, data) do
    case Billing.reverse_failed_refund(row, data) do
      # Delivered again: the reconciliation may be what failed the first time. It
      # books only what the ledger lacks, so running it again is harmless.
      {:ok, :already_reversed} ->
        reconcile_after_failure(row, data)

      {:ok, reversal} ->
        Logger.error(
          "#{data.provider} refund #{data.refund_id} #{code(data[:status])} " <>
            "(#{code(data[:failure_reason])}): the customer did not get the money back. " <>
            "#{Decimal.to_string(reversal.amount)} #{reversal.currency} was put back on the invoice."
        )

        # No LiveView is involved: the provider reported it. The audit row has no actor.
        Activity.log("billing.refund_failed_reversed",
          actor_uuid: nil,
          resource_type: "transaction",
          resource_uuid: reversal.uuid,
          metadata: %{
            "refund_transaction_uuid" => row.uuid,
            "amount" => Decimal.to_string(reversal.amount),
            "currency" => reversal.currency,
            "provider" => data.provider
          }
        )

        reconcile_after_failure(row, data)

      {:error, reason} ->
        Logger.error(
          "#{data.provider} refund #{data.refund_id} failed and could NOT be put back on " <>
            "its invoice: #{brief(reason)}"
        )

        {:error, reason}
    end
  end

  defp failed_refund_rows(data) do
    by_id =
      from(t in Transaction,
        where:
          t.amount < 0 and t.payment_method == ^data.provider and
            t.provider_transaction_id == ^data.refund_id
      )
      |> repo().all()

    if by_id == [], do: failed_refund_by_charge(data), else: by_id
  end

  # Only one candidate, or none: two rows of the same amount on the same charge
  # cannot be told apart, and putting back the wrong one is worse than asking.
  defp failed_refund_by_charge(data) do
    ids = [data[:charge_id], data[:payment_intent_id]] |> Enum.reject(&is_nil/1)

    with [_ | _] <- ids,
         {:ok, amount} <- failure_amount(data) do
      from(t in Transaction,
        where:
          t.amount == ^Decimal.negate(amount) and t.payment_method == ^data.provider and
            is_nil(t.provider_transaction_id) and
            (fragment("?->>'charge_id'", t.provider_data) in ^ids or
               fragment("?->>'payment_intent_id'", t.provider_data) in ^ids) and
            is_nil(fragment("?->>'reversed_by_uuid'", t.provider_data))
      )
      |> repo().all()
      |> case do
        [row] -> [row]
        _ -> []
      end
    else
      _ -> []
    end
  end

  defp failure_amount(%{amount: amount, currency: currency})
       when is_integer(amount) and is_binary(currency),
       do: MinorUnits.from_minor_units(amount, String.upcase(currency))

  defp failure_amount(_data), do: :error

  defp process_setup_completed(data) do
    user_uuid = data[:user_uuid]
    pm_id = data[:provider_payment_method_id]

    cond do
      is_nil(user_uuid) or is_nil(pm_id) ->
        Logger.debug("setup.completed missing user_uuid or provider_payment_method_id")
        {:ok, :ignored}

      payment_method_exists?(data[:provider] || "stripe", pm_id) ->
        {:ok, :already_saved}

      true ->
        attrs = %{
          provider: to_string(data[:provider] || "stripe"),
          provider_payment_method_id: pm_id,
          provider_customer_id: data[:customer_id],
          user_uuid: user_uuid,
          type: data[:type] || "card",
          brand: data[:brand],
          last4: data[:last4],
          exp_month: data[:exp_month],
          exp_year: data[:exp_year],
          status: "active",
          metadata: data[:metadata] || %{}
        }

        case %PaymentMethod{} |> PaymentMethod.changeset(attrs) |> repo().insert() do
          {:ok, pm} ->
            Logger.info("Payment method saved for user #{user_uuid}: #{pm.uuid}")
            {:ok, pm}

          {:error, changeset} ->
            Logger.error(
              "Failed to save payment method from setup.completed: #{inspect(changeset.errors)}"
            )

            {:error, changeset}
        end
    end
  end

  # The ids a refund event names its payment by. Stripe sends a charge and,
  # for anything paid through a PaymentIntent, that too.
  defp refund_payment_ids(data) do
    case [data[:charge_id], data[:payment_intent_id]] |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> {:error, :no_charge_id}
      ids -> {:ok, ids}
    end
  end

  # A payment is recorded under whichever id the event that created it
  # carried: a Checkout payment under its PaymentIntent (`pi_...`, with no
  # charge id anywhere), a saved-card charge under the charge, and the other
  # id may sit in `provider_data`. Only payments (positive amounts) match - a
  # refund recorded without a refund id once reused the charge id, and
  # matched itself on the next refund.
  defp find_payment_transaction(provider_ids, provider) do
    Transaction
    |> where([t], t.amount > 0 and t.payment_method == ^provider)
    |> where(
      [t],
      t.provider_transaction_id in ^provider_ids or
        fragment("?->>'payment_intent_id'", t.provider_data) in ^provider_ids or
        fragment("?->>'charge_id'", t.provider_data) in ^provider_ids
    )
    |> order_by([t], asc: t.inserted_at, asc: t.uuid)
    |> limit(1)
    |> repo().one()
    |> case do
      nil -> {:error, :transaction_not_found}
      tx -> {:ok, tx}
    end
  end

  # The provider's id for THIS refund, when the event has one. EveryPay names
  # a payment and its refund by one reference, which says nothing about which
  # refund this is.
  defp refund_id(data) do
    id = data[:refund_id]
    if id in [data[:charge_id], data[:payment_intent_id]], do: nil, else: id
  end

  # A cumulative total can include earlier refunds missing from the ledger,
  # even when its latest refund id is already recorded. Reconcile the total.
  # The admin's "Already refunded at the provider — only record it" books a refund
  # without the provider's id (`"recorded_as_provider_refund"`). A provider that
  # reports one refund at a time (PayPal, Razorpay) then sends that refund: the
  # booked row, of the same method and amount and not claimed yet, is it. It takes
  # the refund's id and nothing more is booked. (A running total - Stripe, EveryPay
  # - already counts the row against the charge.)
  defp claim_recorded_only_refund(_invoice, %{amount_refunded_total: total}, _amount)
       when is_integer(total),
       do: :ok

  defp claim_recorded_only_refund(invoice, data, amount) do
    case refund_id(data) do
      nil ->
        :ok

      _refund_id ->
        from(t in Transaction,
          where:
            t.invoice_uuid == ^invoice.uuid and t.amount == ^Decimal.negate(amount) and
              t.payment_method == ^data.provider and is_nil(t.provider_transaction_id) and
              fragment("(?->>'recorded_as_provider_refund')::boolean", t.provider_data) == true,
          order_by: [asc: t.inserted_at, asc: t.uuid],
          limit: 1
        )
        |> repo().one()
        |> case do
          nil ->
            :ok

          # The booking rolls back on any refusal, so the row takes the id after it
          # (`claim_row/3`).
          row ->
            {:error, {:recorded_only, row.uuid}}
        end
    end
  end

  defp claim_row(row_uuid, refund_id, data) do
    case repo().get(Transaction, row_uuid) do
      %Transaction{provider_transaction_id: nil} = row ->
        row
        |> Ecto.Changeset.change(
          provider_transaction_id: refund_id,
          provider_data:
            Map.merge(row.provider_data || %{}, %{
              "refund_id" => refund_id,
              "charge_id" => data[:charge_id],
              "payment_intent_id" => data[:payment_intent_id]
            })
        )
        |> repo().update()

      _ ->
        :ok
    end
  end

  defp ensure_refund_not_recorded(_invoice, %{amount_refunded_total: total})
       when is_integer(total),
       do: :ok

  defp ensure_refund_not_recorded(invoice, data) do
    ensure_refund_id_not_recorded(invoice, refund_id(data))
  end

  defp ensure_refund_id_not_recorded(_invoice, nil), do: :ok

  defp ensure_refund_id_not_recorded(invoice, refund_id) do
    recorded? =
      repo().exists?(
        from(t in Transaction,
          where:
            t.invoice_uuid == ^invoice.uuid and t.amount < 0 and
              t.provider_transaction_id == ^refund_id
        )
      )

    if recorded?, do: {:error, :already_recorded}, else: :ok
  end

  # §7/E5: the webhook's own reported amount is a provider minor unit,
  # never a bare "cents" - dividing by a hard-coded 100 was correct only
  # by coincidence, for exactly the currencies that happen to have two
  # decimal places. `webhook_amount/3` below reads the currency the
  # provider's own normalizer already carries alongside the amount
  # (Stripe, Razorpay's payment side, PayPal, and EveryPay all include
  # it) and converts via `MinorUnits.from_minor_units/2` instead.
  #
  # `:indeterminate` here is NOT a currency guess: it is the SAME
  # fallback this function already used whenever the webhook carried no
  # amount at all, now also reached when the webhook's currency is
  # missing or not one this shop recognizes. A provider that genuinely
  # cannot supply a
  # currency (or reports one this shop's `phoenix_kit_currencies` has
  # never heard of) keeps working through this explicit, logged,
  # already-existing path rather than through a guessed conversion
  # factor - it trusts what THIS shop already knows about the invoice
  # instead of a webhook figure it cannot safely interpret.
  defp refund_amount(%{amount_refunded_total: total} = data, invoice, original_tx, payment_ids)
       when is_integer(total) do
    case running_total(data) do
      {:ok, running_total} ->
        unrecorded_refund(running_total, invoice, original_tx, payment_ids)

      # Unlike the fallback below, a running total is never answered with "the
      # whole payment": it is a partial refund as often as not. The event
      # fails, so it is redelivered once the currency is known to the shop.
      :error ->
        Logger.error(
          "Refund webhook for charge #{inspect(data[:charge_id])} (payment intent " <>
            "#{inspect(data[:payment_intent_id])}) reports #{total} in " <>
            "#{code(data[:currency])}, which this shop's currency table cannot convert; " <>
            "nothing was recorded and the event is failed so the provider can redeliver it."
        )

        {:error, :refund_total_indeterminate}
    end
  end

  defp refund_amount(data, invoice, original_tx, _payment_ids) do
    per_refund_amount(data, invoice, original_tx)
  end

  defp running_total(%{amount_refunded_total: total, currency: currency})
       when is_integer(total) and is_binary(currency) do
    case MinorUnits.from_minor_units(total, currency) do
      {:ok, amount} -> {:ok, amount}
      {:error, _reason} -> :error
    end
  end

  defp running_total(_data), do: :error

  defp per_refund_amount(data, invoice, original_tx) do
    case webhook_amount(data, :amount_refunded, :amount) do
      {:ok, amount} ->
        {:ok, amount}

      :indeterminate ->
        # Default to refunding the full original transaction, capped at
        # the invoice's currently paid_amount (record_refund will reject
        # anything larger).
        original = Decimal.abs(original_tx.amount)
        cap = invoice.paid_amount || Decimal.new(0)
        {:ok, if(Decimal.compare(original, cap) == :gt, do: cap, else: original)}
    end
  end

  # Stripe reports a charge's refunds as one running total that grows with
  # every refund. What is new is that total less what the ledger already
  # holds for the payment - which also covers a redelivered event, events
  # arriving out of order, and a refund the host recorded itself after
  # creating it at Stripe.
  #
  # Called inside `record_provider_refund/3`, with the invoice row locked
  # until the ledger insert commits, including when another event reports the
  # same total under a different event id.
  defp unrecorded_refund(total, invoice, original_tx, payment_ids) do
    delta = Decimal.sub(total, recorded_refund_total(invoice, original_tx, payment_ids))

    if Decimal.positive?(delta), do: {:ok, delta}, else: {:error, :already_refunded}
  end

  defp recorded_refund_total(invoice, original_tx, payment_ids) do
    from(t in Transaction,
      where:
        t.invoice_uuid == ^invoice.uuid and t.amount < 0 and
          t.payment_method == ^original_tx.payment_method,
      select: {t.amount, t.provider_data}
    )
    |> repo().all()
    |> Enum.reject(fn {_amount, provider_data} ->
      # A refund the provider failed and billing put back is no longer in the
      # charge's running total either.
      refund_of_other_payment?(provider_data, payment_ids) or
        is_binary((provider_data || %{})["reversed_by_uuid"])
    end)
    |> Enum.reduce(Decimal.new(0), fn {amount, _provider_data}, sum ->
      Decimal.add(sum, Decimal.abs(amount))
    end)
  end

  # A refund this processor recorded names the payment it reversed. One
  # recorded by hand or by the host names none, and counts toward whichever
  # payment of the invoice asks.
  defp refund_of_other_payment?(provider_data, payment_ids) do
    named =
      [provider_data["charge_id"], provider_data["payment_intent_id"]]
      |> Enum.reject(&is_nil/1)

    named != [] and not Enum.any?(named, &(&1 in payment_ids))
  end

  defp refund_description(data) do
    data[:reason] || data[:description] || "Provider refund webhook"
  end

  defp payment_method_exists?(provider, provider_pm_id) do
    repo().exists?(
      from(pm in PaymentMethod,
        where:
          pm.provider == ^to_string(provider) and
            pm.provider_payment_method_id == ^provider_pm_id
      )
    )
  end

  # ===========================================
  # Idempotency & Event Logging
  # ===========================================

  defp upsert_webhook_event(%{event_id: event_id, provider: provider, type: type} = event) do
    attrs = %{
      provider: to_string(provider),
      event_id: event_id,
      event_type: type,
      # `event` is a %Providers.Types.WebhookEventData{} struct, which does not
      # implement Access — bracket syntax (`event[:raw_payload]`) raises. Use
      # Map.get/2 to read the struct field safely.
      payload: Map.get(event, :raw_payload) || %{},
      processed: false,
      retry_count: 0
    }

    %WebhookEvent{}
    |> WebhookEvent.changeset(attrs)
    |> repo().insert()
    |> case do
      {:ok, webhook_event} ->
        {:new, webhook_event}

      {:error, %Ecto.Changeset{errors: errors}} ->
        if Keyword.has_key?(errors, :provider) or Keyword.has_key?(errors, :event_id) do
          existing =
            repo().one(
              from(we in WebhookEvent,
                where: we.provider == ^to_string(provider) and we.event_id == ^event_id
              )
            )

          cond do
            is_nil(existing) -> {:error, :event_log_failed}
            existing.processed -> {:already_processed, existing}
            WebhookEvent.max_retries_exceeded?(existing) -> {:max_retries, existing}
            true -> {:retry, existing}
          end
        else
          {:error, {:invalid_event, errors}}
        end
    end
  end

  # Processed, but with a note: a refund that matched no payment was
  # acknowledged, not applied.
  defp mark_event_processed(%WebhookEvent{} = webhook_event, {:ok, :unmatched_refund}) do
    mark_processed(webhook_event, "refund matches no recorded payment; not applied")
  end

  defp mark_event_processed(%WebhookEvent{} = webhook_event, {:ok, _}) do
    mark_processed(webhook_event, nil)
  end

  defp mark_event_processed(%WebhookEvent{} = webhook_event, {:error, reason}) do
    webhook_event
    |> WebhookEvent.failed_changeset(inspect(reason))
    |> repo().update()
    |> case do
      {:ok, _} ->
        :ok

      {:error, fail_reason} ->
        Logger.warning("Could not mark webhook event failed: #{brief(fail_reason)}")
        :ok
    end
  end

  defp mark_processed(%WebhookEvent{} = webhook_event, note) do
    webhook_event
    |> WebhookEvent.processed_changeset(note)
    |> repo().update()
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not mark webhook event processed: #{brief(reason)}")
        :ok
    end
  end

  # ===========================================
  # Helpers
  # ===========================================

  defp repo, do: RepoHelper.repo()

  defp get_invoice(invoice_id) do
    case Billing.get_invoice(invoice_id) do
      nil -> {:error, :invoice_not_found}
      invoice -> {:ok, invoice}
    end
  end

  defp validate_invoice_status(%Invoice{status: "paid"} = invoice) do
    {:error, {:already_paid, invoice}}
  end

  defp validate_invoice_status(%Invoice{status: "void"} = invoice) do
    {:error, {:invoice_void, invoice}}
  end

  # Delegates to `Invoice.payable?/1` rather than repeating the status list.
  # The two drifted: this gate admitted "draft", which `record_payment/3` now
  # rejects as `:not_payable` - so a draft invoice passed here only to have
  # its payment dropped downstream and the webhook retried forever. One
  # authority on what may take money, not two.
  defp validate_invoice_status(%Invoice{} = invoice) do
    if Invoice.payable?(invoice),
      do: :ok,
      else: {:error, {:invalid_status, invoice.status}}
  end

  defp validate_invoice_status(%{status: status}) do
    {:error, {:invalid_status, status}}
  end

  # Compared case-insensitively: Stripe reports `eur`, the invoice holds `EUR`. A
  # payload with no currency is not refused here (the amount then falls back to the
  # invoice's balance, see payment_amount/2).
  defp validate_payment_currency(%Invoice{currency: expected} = invoice, %{currency: reported})
       when is_binary(reported) and reported != "" do
    if String.upcase(reported) == String.upcase(to_string(expected)),
      do: :ok,
      else: {:error, {:currency_mismatch, invoice}}
  end

  defp validate_payment_currency(_invoice, _data), do: :ok

  defp calculate_payment_amount(invoice, data) do
    {amount, _source} = payment_amount(invoice, data)
    amount
  end

  # `{amount, :reported}` when the event carries the amount, `{amount, :inferred}`
  # when it does not.
  defp payment_amount(invoice, data) do
    case webhook_amount(data, :amount_total, :amount) do
      {:ok, amount} ->
        {amount, :reported}

      # Same "explicit, documented, already-existing path" as
      # refund_amount/4 above — see its comment for why this is not a
      # guess. Use the remaining balance on the invoice instead.
      :indeterminate ->
        {Decimal.sub(invoice.total, invoice.paid_amount || Decimal.new(0)), :inferred}
    end
  end

  # Reads a provider-minor-unit amount out of normalized webhook `data`
  # under `preferred_key` (falling back to `fallback_key` — providers
  # disagree on which one they populate for a given event) together with
  # the currency the SAME normalizer already attaches, and converts via
  # `MinorUnits.from_minor_units/2`. `:indeterminate` covers every case
  # this must not guess through: no usable amount field, no currency
  # alongside it, or a currency this shop's `phoenix_kit_currencies`
  # table does not recognize.
  defp webhook_amount(data, preferred_key, fallback_key) do
    with :error <- webhook_amount_for_key(data, preferred_key),
         :error <- webhook_amount_for_key(data, fallback_key) do
      :indeterminate
    end
  end

  defp webhook_amount_for_key(data, key) do
    case {Map.get(data, key), Map.get(data, :currency)} do
      {amount_cents, currency} when is_integer(amount_cents) and is_binary(currency) ->
        case MinorUnits.from_minor_units(amount_cents, currency) do
          {:ok, amount} ->
            {:ok, amount}

          {:error, :unknown_currency} ->
            Logger.warning(
              "[Billing] webhook amount currency #{code(currency)} is not in this shop's " <>
                "currency table; using the invoice's own balance instead of the " <>
                "webhook's reported amount"
            )

            :error
        end

      {amount_cents, _no_currency} when is_integer(amount_cents) ->
        # An amount with NO currency at all is a normalizer bug, not the
        # ordinary "this event carries no amount under this key" case
        # below - every provider's own normalizer already attaches the
        # currency it read alongside the amount (§7/E5), so this should
        # not happen on a real webhook. Worth surfacing; falls back the
        # same way.
        Logger.warning(
          "[Billing] webhook amount #{amount_cents} under #{inspect(key)} arrived with no " <>
            "currency; using the invoice's own balance instead of the webhook's reported amount"
        )

        :error

      _ ->
        # No amount field at all under this key - the ordinary case for
        # most event types and most providers (a webhook rarely carries
        # BOTH :amount_total and :amount, and plenty carry neither).
        # Stays quiet.
        :error
    end
  end

  defp parse_id(id) when is_binary(id), do: id
  defp parse_id(id) when is_integer(id), do: id
  defp parse_id(_), do: nil
end
