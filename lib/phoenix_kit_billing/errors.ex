defmodule PhoenixKitBilling.Errors do
  @moduledoc """
  Central mapping from the error atoms returned by the billing module's
  context, payment providers, and webhook handlers to translated
  human-readable strings.

  Keeping the API layer locale-agnostic means callers and integration
  consumers can pattern-match on atoms and decide their own presentation.
  Anything user-facing (flash messages, error banners) goes through
  `message/1`, which wraps each mapping in `gettext/1` using the
  module's own `PhoenixKitBilling.Gettext` backend so the strings are
  extractable into `priv/gettext`.

  ## Supported reason shapes

    * plain atoms — `:not_found`, `:card_declined`, `:invalid_signature`, etc.
    * `%Ecto.Changeset{}` — formatted as `"field: message; ..."` so a
      changeset returned alongside domain atoms in a shared `{:error, _}`
      branch still renders readably
    * strings — passed through unchanged (legacy / interpolated messages)
    * anything else — rendered as `"Unexpected error: <inspect>"` so
      nothing silently surfaces a raw struct

  ## Example

      iex> PhoenixKitBilling.Errors.message(:card_declined)
      "The card was declined."
  """

  use Gettext, backend: PhoenixKitBilling.Gettext

  alias PhoenixKit.Utils.Date, as: UtilsDate

  @type error ::
          :already_assigned
          | :already_paid
          | :already_refunded
          | :already_trashed
          | :authentication_failed
          | :can_only_delete_drafts
          | :card_declined
          | :checkout_completed
          | :checkout_reopened
          | {:checkout_not_closed, term()}
          | :payment_service_unanswered
          | {:checkout_still_open, DateTime.t()}
          | :currency_in_use
          | :currency_too_precise
          | :invalid_base_rate
          | :duplicate_event
          | :event_log_failed
          | :exceeds_paid_amount
          | :exceeds_refundable
          | :exceeds_remaining
          | :has_active_subscriptions
          | :has_subscriptions
          | :in_transaction
          | :invalid_amount
          | :invalid_email
          | :invalid_format
          | :invalid_json
          | :invalid_payload
          | :invalid_response
          | :invalid_signature
          | :invalid_timestamp
          | :invoice_not_editable
          | :invoice_not_found
          | :invoice_not_paid
          | :invoice_not_payable
          | :invoice_not_sendable
          | :invoice_not_trashable
          | :invoice_not_void
          | :invoice_not_voidable
          | :invoice_has_payments
          | :invoice_out_of_date
          | :invoice_trashed
          | :invoices_busy
          | :is_default
          | :lock_timeout
          | :max_retries_exceeded
          | :missing_reference
          | :no_charge_id
          | :no_payment_method
          | :no_payments
          | :no_plan
          | :no_provider_payments
          | :no_raw_body
          | :no_recipient_email
          | :no_signature
          | :no_user
          | :not_a_payment
          | :not_a_refund
          | :not_configured
          | :not_found
          | :not_payable
          | :not_refundable
          | :not_supported
          | :not_trashed
          | :nothing_to_pay
          | :order_has_invoices
          | :order_cancelled
          | :order_amount_invoiced
          | :order_currency_changed
          | :order_has_open_invoices
          | :order_not_found
          | :order_not_cancellable
          | :order_not_editable
          | :order_not_payable
          | :order_not_refundable
          | :order_not_reinstatable
          | :order_not_trashable
          | :order_trashed
          | :payment_method_expired
          | :payment_method_not_usable
          | :processing_error
          | :provider_not_available
          | :provider_not_found
          | :receipt_already_generated
          | :receipt_not_generated
          | :receipt_not_sendable
          | :refund_unresolved
          | :refund_key_reused
          | :refund_failed_use_new_key
          | :refund_found_at_provider
          | {:refund_already_recorded, map()}
          | {:refund_repeat_unconfirmed, [String.t()]}
          | {:remaining, Decimal.t()}
          | :request_failed
          | :requires_action
          | :signature_mismatch
          | :subscription_busy
          | :subscription_changed
          | :subscription_not_changeable
          | :subscription_not_pausable
          | :subscription_not_resumable
          | :subscription_period_billed
          | :subscription_type_inactive
          | :subscription_type_interval_in_use
          | :subscription_type_not_found
          | :subscription_type_price_changed
          | :timestamp_too_old
          | :transaction_not_found
          | {:charged_not_recorded, term()}
          | {:first_charge_retrying, term()}
          | {:payment_uncertain, term()}
          | {:not_charged, term()}
          | {:outcome_unknown, term()}
          | {:charge_not_attempted, term()}
          | :currency_not_supported
          | :payment_uncertain
          | :payment_under_review
          | :period_invoice_open
          | {:refunded_not_recorded, term(), term()}
          | :unknown_event
          | :user_not_assignable
          | :user_not_found

  @doc """
  Translates an error reason (atom, string, or any term) into a
  user-facing string via gettext.
  """
  @spec message(error() | term()) :: String.t()
  def message(:already_assigned), do: gettext("This order already belongs to another user.")
  def message(:already_paid), do: gettext("This has already been paid.")
  def message(:already_refunded), do: gettext("This payment has already been refunded.")

  def message(:already_recorded),
    do: gettext("This refund id is already recorded on this invoice.")

  def message(:already_trashed), do: gettext("This record is already in the trash.")

  def message(:authentication_failed),
    do: gettext("Authentication with the payment provider failed.")

  def message(:can_only_delete_drafts), do: gettext("Only draft records can be deleted.")
  def message(:card_declined), do: gettext("The card was declined.")

  def message(:checkout_completed),
    do:
      gettext(
        "The customer has already paid through the open checkout; the payment is on its way."
      )

  def message(:checkout_reopened),
    do: gettext("A new checkout was opened for this invoice meanwhile. Try again.")

  def message(:currency_in_use), do: gettext("This currency is in use and cannot be removed.")

  def message(:invalid_base_rate),
    do: gettext("The exchange rate of this currency is missing or zero.")

  def message(:currency_too_precise),
    do:
      gettext(
        "This currency has more than two decimal places, which billing's amounts cannot hold."
      )

  def message(:duplicate_event), do: gettext("This event has already been processed.")
  def message(:event_log_failed), do: gettext("Failed to record the billing event.")
  def message(:exceeds_paid_amount), do: gettext("The amount exceeds the amount paid.")

  def message(:exceeds_refundable),
    do: gettext("The amount exceeds what the provider payments can give back.")

  def message(:exceeds_remaining), do: gettext("The amount exceeds the remaining balance.")

  def message(:has_active_subscriptions),
    do: gettext("Cannot proceed while there are active subscriptions.")

  def message(:has_subscriptions),
    do: gettext("Cannot proceed while there are existing subscriptions.")

  def message(:in_transaction),
    do: gettext("A payment cannot be started inside a database transaction.")

  def message(:invalid_amount), do: gettext("The amount is invalid.")
  def message(:invalid_email), do: gettext("The email address is invalid.")
  def message(:invalid_format), do: gettext("The format is invalid.")
  def message(:invalid_json), do: gettext("The response was not valid JSON.")
  def message(:invalid_payload), do: gettext("The webhook payload is invalid.")

  def message(:invalid_response),
    do: gettext("The payment provider returned an invalid response.")

  def message(:invalid_signature), do: gettext("The webhook signature is invalid.")
  def message(:invalid_timestamp), do: gettext("The webhook timestamp is invalid.")

  def message(:invoices_busy),
    do: gettext("An invoice of this order is being changed. Try again.")

  def message(:invoice_not_editable), do: gettext("This invoice can no longer be edited.")
  def message(:invoice_not_found), do: gettext("Invoice not found.")
  def message(:invoice_not_paid), do: gettext("This invoice has not been paid.")

  def message(:invoice_not_payable),
    do: gettext("This invoice cannot be paid in its current state.")

  def message(:invoice_not_sendable),
    do: gettext("This invoice cannot be sent in its current state.")

  def message(:invoice_not_trashable),
    do:
      gettext(
        "Only a draft invoice that was never sent can be moved to the trash. Void an issued invoice instead."
      )

  def message(:invoice_not_void), do: gettext("This invoice has not been voided.")

  def message(:invoice_not_voidable),
    do: gettext("This invoice cannot be voided in its current state.")

  def message(:invoice_has_payments),
    do: gettext("This invoice has payments on it. Refund them before voiding it.")

  def message(:invoice_out_of_date),
    do: gettext("This invoice no longer matches its order. Void it and start the payment again.")

  def message(:invoice_trashed),
    do: gettext("This invoice is in the trash. Restore it to change it.")

  def message(:is_default), do: gettext("The default item cannot be removed.")

  def message(:lock_timeout),
    do: gettext("A payment for this order is already being started. Try again in a moment.")

  def message(:max_retries_exceeded),
    do: gettext("This event exceeded the maximum number of retries.")

  def message(:missing_reference), do: gettext("A required reference is missing.")
  def message(:no_charge_id), do: gettext("No charge identifier is available.")
  def message(:no_payment_method), do: gettext("No payment method is available.")
  def message(:no_payments), do: gettext("There are no payments to process.")
  def message(:no_plan), do: gettext("No plan is associated with this record.")

  def message(:no_provider_payments),
    do: gettext("Nothing on this invoice was paid through a payment provider.")

  def message(:no_raw_body), do: gettext("The webhook request body is missing.")
  def message(:no_recipient_email), do: gettext("No recipient email address is available.")
  def message(:no_signature), do: gettext("The webhook signature header is missing.")
  def message(:no_user), do: gettext("No user is associated with this record.")
  def message(:not_a_payment), do: gettext("This transaction is not a payment.")
  def message(:not_a_refund), do: gettext("This transaction is not a refund.")
  def message(:not_configured), do: gettext("The payment provider is not configured.")
  def message(:not_found), do: gettext("The requested record was not found.")
  def message(:not_payable), do: gettext("This record cannot be paid in its current state.")
  def message(:not_refundable), do: gettext("This record cannot be refunded.")
  def message(:not_supported), do: gettext("This operation is not supported.")
  def message(:not_trashed), do: gettext("This record is not in the trash.")
  def message(:nothing_to_pay), do: gettext("There is nothing left to pay.")

  def message(:order_has_invoices),
    do: gettext("This order has invoices and cannot be deleted.")

  def message(:order_cancelled),
    do: gettext("This order is cancelled and cannot take this invoice.")

  def message(:order_amount_invoiced),
    do:
      gettext(
        "The total and currency of this order cannot change while it has an open invoice. Void the invoice or move it to the trash first."
      )

  def message(:order_has_open_invoices),
    do: gettext("This order has an invoice that is neither void nor in the trash.")

  def message(:order_not_cancellable),
    do: gettext("This order cannot be cancelled in its current state.")

  def message(:order_currency_changed),
    do: gettext("The currency of this order was changed. Check the amounts and save again.")

  def message(:order_not_editable), do: gettext("This order can no longer be edited.")
  def message(:order_not_found), do: gettext("Order not found.")
  def message(:order_not_payable), do: gettext("This order cannot be paid in its current state.")
  def message(:order_not_refundable), do: gettext("This order cannot be refunded.")

  def message(:order_not_reinstatable),
    do: gettext("Only a cancelled order can be reinstated.")

  def message(:order_not_trashable),
    do: gettext("Only a draft or cancelled order can be moved to the trash.")

  def message(:order_trashed), do: gettext("This order is in the trash. Restore it to change it.")

  def message(:payment_method_expired), do: gettext("The payment method has expired.")
  def message(:payment_method_not_usable), do: gettext("This payment method cannot be used.")
  def message(:processing_error), do: gettext("An error occurred while processing the payment.")
  def message(:provider_not_available), do: gettext("The payment provider is not available.")
  def message(:provider_not_found), do: gettext("The payment provider was not found.")
  def message(:receipt_already_generated), do: gettext("A receipt has already been generated.")
  def message(:receipt_not_generated), do: gettext("No receipt has been generated yet.")

  def message(:receipt_not_sendable),
    do: gettext("This receipt cannot be sent in its current state.")

  def message({:refund_already_recorded, %{amount: amount}}),
    do:
      gettext(
        "A refund of %{amount} is already recorded on this invoice. Nothing was sent: confirm that this is one more refund.",
        amount: Decimal.to_string(amount, :normal)
      )

  def message({:refund_repeat_unconfirmed, _seen}),
    do:
      gettext(
        "Another refund was recorded after this request was sent. Nothing was sent: confirm before sending it again."
      )

  def message(:refund_key_reused),
    do: gettext("This idempotency key belongs to a refund of another amount.")

  def message(:refund_failed_use_new_key),
    do: gettext("The refund under this key failed at the payment provider: use a new key.")

  def message(:refund_found_at_provider),
    do:
      gettext(
        "The payment provider shows a refund that is not recorded here: record it on the invoice."
      )

  def message({:remaining, amount}),
    do: gettext("%{amount} remain to be refunded.", amount: Decimal.to_string(amount, :normal))

  def message(:refund_unresolved),
    do:
      gettext(
        "An earlier refund on this invoice has no clear outcome yet. Settle it first: it is shown on the invoice page."
      )

  def message({:outcome_unknown, _detail}),
    do:
      gettext(
        "The payment provider did not say whether the refund was made. Check there before refunding again."
      )

  def message(:request_failed), do: gettext("The request to the payment provider failed.")

  def message(:requires_action),
    do: gettext("Additional action is required to complete the payment.")

  def message(:signature_mismatch), do: gettext("The webhook signature does not match.")

  def message(:subscription_busy),
    do: gettext("A charge is in progress: try again in a minute.")

  def message(:subscription_changed),
    do: gettext("The subscription has changed since the page was opened. Check it and try again.")

  def message(:subscription_not_changeable),
    do: gettext("This subscription's plan cannot be changed in its current state.")

  def message(:subscription_not_pausable),
    do: gettext("Only an active or trialing subscription can be paused.")

  def message(:subscription_period_billed),
    do:
      gettext(
        "This subscription cannot be extended while it is past due or its current period is already billed. If the customer has paid another way, mark the invoice of the period as paid: the next period then starts by itself."
      )

  def message(:subscription_not_resumable),
    do: gettext("Only a paused subscription or a pending cancellation can be resumed.")

  def message(:subscription_type_inactive),
    do: gettext("This subscription type is no longer offered.")

  def message(:subscription_type_interval_in_use) do
    gettext(
      "The billing interval cannot change while subscriptions use this type. Create a new subscription type for another interval."
    )
  end

  def message(:subscription_type_not_found), do: gettext("Subscription type not found.")

  def message(:subscription_type_price_changed) do
    gettext(
      "The terms of this subscription type have changed since the page was opened. Check the price and the billing interval, then confirm again."
    )
  end

  def message(:timestamp_too_old), do: gettext("The webhook timestamp is too old.")
  def message(:transaction_not_found), do: gettext("Transaction not found.")
  def message(:unknown_event), do: gettext("The webhook event type is not recognized.")

  def message(:user_not_assignable),
    do:
      gettext("This user cannot be given an order: the account is inactive or a service account.")

  def message(:user_not_found), do: gettext("User not found.")

  def message({:charged_not_recorded, :currency_mismatch}) do
    gettext(
      "The payment was taken in another currency than the invoice's and was not recorded. It is held on the invoice: refund it at the provider or record it by hand."
    )
  end

  def message({:payment_uncertain, _reason}), do: message(:payment_uncertain)
  def message({:not_charged, reason}), do: message(reason)
  def message({:charge_not_attempted, reason}), do: message(reason)

  def message(:payment_uncertain) do
    gettext(
      "The charge may have gone through at the payment provider. Check the provider before charging again."
    )
  end

  def message(:payment_service_unanswered),
    do: gettext("The payment could not be started. Please try again later.")

  def message({:checkout_still_open, until}),
    do:
      gettext(
        "The payment page is still open until %{time}, and the payment provider did not answer: try again later.",
        time: UtilsDate.format_datetime_full_with_user_format(until)
      )

  def message(:payment_under_review),
    do: gettext("A payment for this invoice is being reviewed.")

  def message(:currency_not_supported),
    do: gettext("This payment method does not take payments in this invoice's currency.")

  def message(:period_invoice_open) do
    gettext(
      "The invoice of the period that ended while the subscription was paused is still open. Void it, or record its payment, before resuming."
    )
  end

  def message({:charged_not_recorded, _reason}) do
    gettext("The payment was taken but could not be recorded. Reconcile it by hand.")
  end

  def message({:first_charge_retrying, :charge_unanswered}) do
    gettext(
      "The payment provider did not answer. The subscription is past due and the same payment is asked again every hour; it will not be taken twice."
    )
  end

  def message({:first_charge_retrying, _reason}) do
    gettext(
      "The first payment did not go through (a provider or connection problem, not a refusal). The subscription is past due and the payment will be retried."
    )
  end

  def message({:checkout_not_closed, _reason}) do
    gettext(
      "The open checkout could not be closed at the payment provider, so the invoice was not voided."
    )
  end

  def message({:refunded_not_recorded, _refund, _reason}) do
    gettext(
      "The refund was made at the provider but could not be recorded. Reconcile it by hand."
    )
  end

  def message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", fn _ -> option_text(value) end)
      end)
    end)
    |> Enum.map_join("; ", fn {field, errors} -> "#{field}: #{Enum.join(errors, ", ")}" end)
  end

  def message(reason) when is_binary(reason), do: reason

  def message(reason) do
    gettext("Unexpected error: %{reason}", reason: inspect(reason))
  end

  # A validation option is not always text: a cast error carries its type,
  # e.g. `{:array, :string}`, which has no `String.Chars`.
  defp option_text(value) when is_binary(value) or is_atom(value) or is_number(value),
    do: to_string(value)

  defp option_text(value), do: inspect(value)
end
