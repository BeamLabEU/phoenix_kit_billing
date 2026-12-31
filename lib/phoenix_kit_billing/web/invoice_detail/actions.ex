defmodule PhoenixKitBilling.Web.InvoiceDetail.Actions do
  @moduledoc """
  Action handlers for the invoice detail LiveView.

  Contains business logic for payment recording, refunds,
  sending documents, voiding, and receipt generation.
  Each function takes a socket and returns `{:noreply, socket}`.
  """

  use Gettext, backend: PhoenixKitBilling.Gettext

  import Phoenix.LiveView, only: [clear_flash: 2, put_flash: 3, redirect: 2]
  import PhoenixKitBilling.Web.Components.TrashMark, only: [trashed_by_email: 1]

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.Invoice
  alias PhoenixKitBilling.LockWait
  alias PhoenixKitBilling.Paths
  alias PhoenixKitBilling.Web.InvoiceDetail.Helpers
  alias PhoenixKitBilling.Workers.SubscriptionCharge

  def record_payment(socket) do
    %{
      invoice: invoice,
      payment_amount: amount,
      payment_description: desc,
      selected_payment_method: payment_method
    } = socket.assigns

    current_scope = socket.assigns[:phoenix_kit_current_scope]

    attrs = %{
      amount: amount,
      payment_method: payment_method,
      description: if(desc == "", do: nil, else: desc)
    }

    case LockWait.short(fn -> Billing.record_payment(invoice, attrs, current_scope) end) do
      {:ok, transaction} ->
        Activity.log("billing.payment_recorded",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "transaction",
          resource_uuid: transaction.uuid,
          metadata: %{
            "invoice_number" => invoice.invoice_number,
            "amount" => to_string(amount),
            "currency" => invoice.currency
          }
        )

        socket = reload_invoice(socket)

        # After the payment is committed. Best-effort by construction: a
        # notification reports a recorded payment and must not be able to
        # undo it. The amount RECORDED is passed explicitly - a partial
        # payment must not be announced as the invoice total.
        _ =
          PhoenixKitBilling.Notifications.payment_received(
            socket.assigns.invoice,
            transaction.amount
          )

        {:noreply,
         socket
         |> Phoenix.Component.assign(:show_payment_modal, false)
         |> put_flash(:info, gettext("Payment recorded successfully"))}

      {:error, :not_payable} ->
        {:noreply,
         put_flash(socket, :error, gettext("Invoice cannot receive payments in current status"))}

      {:error, :exceeds_remaining} ->
        {:noreply, put_flash(socket, :error, gettext("Payment amount exceeds remaining balance"))}

      {:error, :invalid_amount} ->
        {:noreply, put_flash(socket, :error, gettext("Invalid payment amount"))}

      {:error, changeset} when is_struct(changeset, Ecto.Changeset) ->
        {:noreply, put_flash(socket, :error, gettext("Failed to record payment"))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to record payment: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  def pay_with_provider(socket, provider_str) do
    provider = String.to_existing_atom(provider_str)
    invoice = socket.assigns.invoice

    success_url = Routes.base_url() <> Paths.invoice_detail(invoice.uuid) <> "?payment=success"
    cancel_url = Routes.base_url() <> Paths.invoice_detail(invoice.uuid) <> "?payment=cancelled"

    opts = [
      success_url: success_url,
      cancel_url: cancel_url,
      currency: invoice.currency,
      metadata: %{
        invoice_uuid: invoice.uuid,
        invoice_number: invoice.invoice_number
      }
    ]

    socket = Phoenix.Component.assign(socket, :checkout_loading, provider)

    case LockWait.short(fn -> Billing.create_checkout_session(invoice, provider, opts) end) do
      {:ok, checkout_url} when is_binary(checkout_url) ->
        {:noreply, redirect(socket, external: checkout_url)}

      {:error, :provider_not_available} ->
        {:noreply,
         socket
         |> Phoenix.Component.assign(:checkout_loading, nil)
         |> put_flash(
           :error,
           gettext("Payment provider %{provider} is not available", provider: provider)
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> Phoenix.Component.assign(:checkout_loading, nil)
         |> put_flash(
           :error,
           gettext("Failed to create checkout session: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  # `params` of the submit carry the tick of what the dialog showed (`refund_held`).
  def record_refund(socket, params \\ %{})

  # A submit from a dialog no longer open is the same press arriving again.
  def record_refund(%{assigns: %{show_refund_modal: false}} = socket, _params),
    do: {:noreply, socket}

  def record_refund(socket, params) do
    # What was shown is answered once: the box is asked for again if it still applies.
    held = socket.assigns[:refund_held]
    socket = Phoenix.Component.assign(socket, :refund_held, nil)

    %{
      invoice: invoice,
      refund_amount: amount,
      refund_description: desc,
      selected_refund_payment_method: payment_method
    } = socket.assigns

    current_scope = socket.assigns[:phoenix_kit_current_scope]

    if desc == "" do
      {:noreply, put_flash(socket, :error, gettext("Refund reason is required"))}
    else
      attrs = %{
        amount: amount,
        payment_method: payment_method,
        description: desc
      }

      # A provider with a payment on this invoice returns the money there; any
      # other method only records a refund made outside billing, and so does a
      # provider refund the operator already made in the provider's dashboard
      # ("Already refunded at the provider").
      if Helpers.provider_refundable(invoice, payment_method) &&
           socket.assigns[:refund_record_only] != true do
        attrs =
          attrs
          |> Map.put(:provider, payment_method)
          |> Map.put(
            :idempotency_key,
            refund_key(socket.assigns[:refund_idempotency_key], amount)
          )
          |> Map.put(:key_source, :dialog)
          |> confirmed(held, params)

        refund_at_provider(socket, invoice, attrs)
      else
        attrs = recorded_only_attrs(socket, invoice, attrs)

        record_refund_only(socket, invoice, attrs, current_scope)
      end
    end
  end

  # The confirmation names what the admin saw, so that it does not cover a refund
  # recorded since (`ProviderRefunds`).
  defp confirmed(attrs, %{kind: :recorded, seen: seen}, %{"refund_confirmed" => "true"}),
    do: Map.put(attrs, :confirmed_another, seen)

  defp confirmed(attrs, %{kind: :repeat, seen: seen}, %{"refund_confirmed" => "true"}),
    do: Map.put(attrs, :confirmed_repeat, seen)

  defp confirmed(attrs, _held, _params), do: attrs

  @doc "A new nonce for the refund dialog's provider idempotency keys."
  def new_refund_key, do: "pkb-admin-refund:" <> Ecto.UUID.generate()

  # A request that was refused made nothing, and its key would bring the same answer
  # back (Stripe keeps a refusal with it): the next submit is a new request. Without
  # a clear answer, or with a refund still unresolved, the key stays.
  defp renew_refund_key(socket, {:outcome_unknown, _}), do: socket

  defp renew_refund_key(socket, _refused) do
    if Invoice.refund_pending(socket.assigns.invoice),
      do: socket,
      else: Phoenix.Component.assign(socket, :refund_idempotency_key, new_refund_key())
  end

  # The provider idempotency key of the dialog: its nonce and the
  # amount, so a corrected amount is a new request and the same one is not.
  # No dialog opened (a crafted event): the per-payment default key.
  defp refund_key(nil, _amount), do: nil

  defp refund_key(nonce, amount) do
    amount =
      case Decimal.parse(String.trim(to_string(amount || ""))) do
        {decimal, ""} -> decimal |> Decimal.normalize() |> Decimal.to_string(:normal)
        _ -> "all"
      end

    "#{nonce}:#{amount}"
  end

  # A provider refund the operator made in the provider's dashboard: booked here
  # with a mark, so that the provider's own report of it, when one arrives without
  # a running total (PayPal, Razorpay), is matched to this row instead of booked
  # again (`WebhookProcessor`).
  # With the provider's refund id it is booked under it, as the provider's own
  # webhook and a later failure of it name it.
  defp recorded_only_attrs(socket, invoice, attrs) do
    if socket.assigns[:refund_record_only] == true and
         Helpers.provider_refundable(invoice, attrs.payment_method) do
      case socket.assigns[:refund_provider_id] do
        id when is_binary(id) and id != "" ->
          attrs
          |> Map.put(:provider_transaction_id, id)
          |> Map.put(:provider_data, %{"recorded_as_provider_refund" => true, "refund_id" => id})

        _ ->
          Map.put(attrs, :provider_data, %{"recorded_as_provider_refund" => true})
      end
    else
      attrs
    end
  end

  defp refund_at_provider(socket, invoice, attrs) do
    current_scope = socket.assigns[:phoenix_kit_current_scope]

    socket = socket |> clear_flash(:error) |> clear_flash(:info)

    case Billing.refund_at_provider(invoice, attrs, current_scope) do
      {:ok, results} ->
        log_refunds(socket, invoice, attrs, results)

        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_refund_modal, false)
         |> put_flash(
           :info,
           gettext("Refund made at %{provider} and recorded",
             provider: Helpers.format_payment_method_name(attrs.provider)
           )
         )}

      {:error, {:partially_refunded, results, {:remaining, left}}} ->
        log_refunds(socket, invoice, attrs, results)

        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_refund_modal, false)
         |> put_flash(:error, partial_message(attrs.amount, left, invoice.currency))}

      {:error, {:partially_refunded, results, reason}} ->
        log_refunds(socket, invoice, attrs, results)

        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_refund_modal, false)
         |> put_flash(
           :error,
           gettext("Only part of the refund was made: %{reason}", reason: Errors.message(reason))
         )}

      {:error, {:refunded_not_recorded, _refund, _reason}} ->
        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_refund_modal, false)
         |> put_flash(
           :error,
           gettext(
             "The refund was made at the provider but could not be recorded; the provider's webhook will record it."
           )
         )}

      # Nothing was sent: the dialog shows what is recorded and asks.
      {:error, {:refund_already_recorded, held} = reason} ->
        ask_again(socket, Map.put(held, :kind, :recorded), reason)

      {:error, {:refund_repeat_unconfirmed, seen} = reason} ->
        ask_again(socket, %{kind: :repeat, seen: seen}, reason)

      {:error, reason} ->
        # Reloaded: a refund with no clear answer is now shown on the page, and is
        # what holds the retry to the key already sent (`ProviderRefunds`).
        {:noreply,
         socket
         |> reload_invoice()
         |> renew_refund_key(reason)
         |> put_flash(
           :error,
           gettext("Refund failed: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  # A blank amount asked for all that was left, and there is no figure to name.
  defp partial_message(amount, left, currency) do
    case Decimal.cast(String.trim(to_string(amount))) do
      {:ok, requested} ->
        gettext("%{done} of %{requested} %{currency} refunded, %{left} remain.",
          done: requested |> Decimal.sub(left) |> Decimal.to_string(:normal),
          requested: Decimal.to_string(requested, :normal),
          currency: currency,
          left: Decimal.to_string(left, :normal)
        )

      :error ->
        Errors.message({:remaining, left})
    end
  end

  defp ask_again(socket, held, reason) do
    {:noreply,
     socket
     |> reload_invoice()
     |> renew_refund_key(reason)
     |> Phoenix.Component.assign(:refund_held, held)
     |> put_flash(:error, Errors.message(reason))}
  end

  # A refund already in the ledger (the webhook booked it first, or a retry got the
  # same refund back) was logged when it was booked.
  defp log_refunds(socket, invoice, attrs, results) do
    results
    |> Enum.filter(&match?(%{transaction: %{}}, &1))
    |> Enum.each(fn %{refund: refund, transaction: transaction} ->
      Activity.log("billing.refund_recorded",
        actor_uuid: actor_uuid(socket),
        actor_role: actor_role(socket),
        resource_type: "transaction",
        resource_uuid: transaction.uuid,
        metadata: %{
          "invoice_number" => invoice.invoice_number,
          "amount" => to_string(refund.amount),
          "currency" => invoice.currency,
          "provider" => attrs.provider,
          "provider_refund_id" => refund.id
        }
      )
    end)
  end

  defp record_refund_only(socket, invoice, attrs, current_scope) do
    case LockWait.short(fn -> Billing.record_refund(invoice, attrs, current_scope) end) do
      {:ok, transaction} ->
        Activity.log("billing.refund_recorded",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "transaction",
          resource_uuid: transaction.uuid,
          metadata: %{
            "invoice_number" => invoice.invoice_number,
            "amount" => to_string(attrs.amount),
            "currency" => invoice.currency
          }
        )

        socket = reload_invoice(socket)

        {:noreply,
         socket
         |> Phoenix.Component.assign(:show_refund_modal, false)
         |> put_flash(:info, gettext("Refund recorded successfully"))}

      {:error, :already_recorded} ->
        {:noreply,
         put_flash(socket, :error, gettext("This refund id is already recorded on this invoice."))}

      {:error, :not_refundable} ->
        {:noreply, put_flash(socket, :error, gettext("Invoice has no payments to refund"))}

      {:error, :exceeds_paid_amount} ->
        {:noreply, put_flash(socket, :error, gettext("Refund amount exceeds paid amount"))}

      {:error, :invalid_amount} ->
        {:noreply, put_flash(socket, :error, gettext("Invalid refund amount"))}

      {:error, :subscription_busy} ->
        {:noreply, put_flash(socket, :error, Errors.message(:subscription_busy))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to record refund"))}
    end
  end

  # A customer cannot open the admin print pages, so an email links to the signed
  # public payment page (it shows paid and void invoices too), for guests and account
  # holders alike, and to nothing when links cannot be signed. Receipts, credit notes
  # and payment confirmations have no public page yet: their emails carry no link
  # (the templates drop the button) rather than one to a page the customer is refused.
  @doc false
  def invoice_url(invoice) do
    if PhoenixKitBilling.InvoiceLinks.available?(),
      do: PhoenixKitBilling.InvoiceLinks.pay_url(invoice)
  end

  def send_invoice(socket) do
    invoice = socket.assigns.invoice
    email = socket.assigns.send_email

    case LockWait.short(fn ->
           Billing.send_invoice(invoice, invoice_url: invoice_url(invoice) || "", to_email: email)
         end) do
      {:ok, updated_invoice, email_result} ->
        Activity.log("billing.invoice_sent",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: updated_invoice.uuid,
          metadata: %{
            "invoice_number" => updated_invoice.invoice_number,
            "status" => updated_invoice.status
          }
        )

        # Issuing IS sending, from the customer's point of view.
        _ = PhoenixKitBilling.Notifications.invoice_issued(updated_invoice)

        {kind, message} = send_email_flash(:invoice, email, email_result)

        {:noreply,
         socket
         |> Phoenix.Component.assign(:invoice, updated_invoice)
         |> Phoenix.Component.assign(:show_send_modal, false)
         |> put_flash(kind, message)}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to send invoice: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  def send_receipt(socket) do
    invoice = socket.assigns.invoice
    email = socket.assigns.send_receipt_email

    case Billing.send_receipt(invoice, to_email: email) do
      {:ok, updated_invoice, email_result} ->
        Activity.log("billing.receipt_sent",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: updated_invoice.uuid,
          metadata: %{
            "invoice_number" => updated_invoice.invoice_number,
            "status" => updated_invoice.status
          }
        )

        {kind, message} = send_email_flash(:receipt, email, email_result)

        {:noreply,
         socket
         |> Phoenix.Component.assign(:invoice, updated_invoice)
         |> Phoenix.Component.assign(:show_send_receipt_modal, false)
         |> put_flash(kind, message)}

      {:error, :invoice_not_paid} ->
        {:noreply,
         put_flash(socket, :error, gettext("Invoice must be paid before sending receipt"))}

      {:error, :receipt_not_generated} ->
        {:noreply, put_flash(socket, :error, gettext("Receipt has not been generated yet"))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to send receipt: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  def send_credit_note(socket) do
    invoice = socket.assigns.invoice
    email = socket.assigns.send_credit_note_email
    transaction_uuid = socket.assigns.send_credit_note_transaction_uuid
    transaction = Enum.find(socket.assigns.transactions, &(&1.uuid == transaction_uuid))

    with %{} <- transaction,
         {:ok, updated_transaction, email_result} <-
           Billing.send_credit_note(invoice, transaction, to_email: email) do
      Activity.log("billing.credit_note_sent",
        actor_uuid: actor_uuid(socket),
        actor_role: actor_role(socket),
        resource_type: "transaction",
        resource_uuid: updated_transaction.uuid,
        metadata: %{"invoice_number" => invoice.invoice_number}
      )

      updated_transactions =
        update_transaction_in_list(socket.assigns.transactions, updated_transaction)

      {kind, message} = send_email_flash(:credit_note, email, email_result)

      {:noreply,
       socket
       |> Phoenix.Component.assign(:transactions, updated_transactions)
       |> Phoenix.Component.assign(:show_send_credit_note_modal, false)
       |> Phoenix.Component.assign(:send_credit_note_transaction_uuid, nil)
       |> put_flash(kind, message)}
    else
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Transaction not found"))}

      {:error, :not_a_refund} ->
        {:noreply, put_flash(socket, :error, gettext("Transaction is not a refund"))}

      {:error, :no_recipient_email} ->
        {:noreply, put_flash(socket, :error, gettext("No recipient email address"))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to send credit note: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  def send_payment_confirmation(socket) do
    invoice = socket.assigns.invoice
    email = socket.assigns.send_payment_confirmation_email
    transaction_uuid = socket.assigns.send_payment_confirmation_transaction_uuid
    transaction = Enum.find(socket.assigns.transactions, &(&1.uuid == transaction_uuid))

    with %{} <- transaction,
         {:ok, updated_transaction, email_result} <-
           Billing.send_payment_confirmation(invoice, transaction, to_email: email) do
      Activity.log("billing.payment_confirmation_sent",
        actor_uuid: actor_uuid(socket),
        actor_role: actor_role(socket),
        resource_type: "transaction",
        resource_uuid: updated_transaction.uuid,
        metadata: %{"invoice_number" => invoice.invoice_number}
      )

      updated_transactions =
        update_transaction_in_list(socket.assigns.transactions, updated_transaction)

      {kind, message} = send_email_flash(:payment_confirmation, email, email_result)

      {:noreply,
       socket
       |> Phoenix.Component.assign(:transactions, updated_transactions)
       |> Phoenix.Component.assign(:show_send_payment_confirmation_modal, false)
       |> Phoenix.Component.assign(:send_payment_confirmation_transaction_uuid, nil)
       |> put_flash(kind, message)}
    else
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Transaction not found"))}

      {:error, :not_a_payment} ->
        {:noreply, put_flash(socket, :error, gettext("Transaction is not a payment"))}

      {:error, :no_recipient_email} ->
        {:noreply, put_flash(socket, :error, gettext("No recipient email address"))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to send payment confirmation: %{reason}",
             reason: Errors.message(reason)
           )
         )}
    end
  end

  def void_invoice(socket, reason, void_anyway? \\ false, reviewed? \\ false) do
    actor_uuid = actor_uuid(socket)

    opts = [
      actor_uuid: actor_uuid,
      close_checkout: not void_anyway?,
      void_under_review: reviewed?
    ]

    case LockWait.short(fn -> Billing.void_invoice(socket.assigns.invoice, reason, opts) end) do
      {:ok, invoice} ->
        Activity.log("billing.invoice_voided",
          actor_uuid: actor_uuid,
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          # Not the reason: it is free text, and it is kept on the invoice's void trail.
          metadata:
            %{"invoice_number" => invoice.invoice_number, "status" => invoice.status}
            |> then(&if(void_anyway?, do: Map.put(&1, "checkout_left_open", true), else: &1))
            |> then(&if(reviewed?, do: Map.put(&1, "voided_under_review", true), else: &1))
        )

        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(show_void_modal: false, void_checkout_unreachable: false)
         |> put_flash(:info, gettext("Invoice voided"))}

      # The provider could not be reached to close the customer's checkout: the
      # dialog stays open and offers "Void anyway".
      {:error, {:checkout_not_closed, _reason} = reason} ->
        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(void_checkout_unreachable: true)
         |> put_flash(
           :error,
           gettext("Failed to void invoice: %{reason}", reason: Errors.message(reason))
         )}

      {:error, reason} ->
        # The page may be showing a status the invoice has since left (a
        # payment landed), so show what is stored now.
        socket = reload_invoice(socket)

        {:noreply,
         socket
         |> Phoenix.Component.assign(:show_void_modal, false)
         |> put_flash(:error, void_failure(reason, socket.assigns.invoice))}
    end
  end

  def revoke_pay_link(socket) do
    invoice = socket.assigns.invoice

    case LockWait.short(fn -> Billing.revoke_invoice_pay_links(invoice) end) do
      {:ok, _invoice} ->
        Activity.log("billing.pay_link_revoked",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          metadata: %{"invoice_number" => invoice.invoice_number}
        )

        {:noreply,
         socket
         |> reload_invoice()
         |> put_flash(:info, gettext("The old payment link no longer works. Send the new one."))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  end

  def resolve_unbooked_payment(socket, index) do
    invoice = socket.assigns.invoice

    case LockWait.short(fn ->
           Billing.resolve_unbooked_payment(invoice, index, actor_uuid: actor_uuid(socket))
         end) do
      {:ok, _invoice} ->
        Activity.log("billing.unbooked_payment_resolved",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          metadata: %{"invoice_number" => invoice.invoice_number, "index" => index}
        )

        {:noreply,
         socket
         |> reload_invoice()
         |> put_flash(:info, gettext("Marked as dealt with."))}

      {:error, reason} ->
        {:noreply, socket |> reload_invoice() |> put_flash(:error, Errors.message(reason))}
    end
  end

  def confirm_no_refund(socket, key) do
    clear_refund_mark(
      socket,
      &Billing.confirm_no_refund_made(&1, key),
      "billing.refund_not_made_confirmed"
    )
  end

  def dismiss_unrecorded_refund(socket, key) do
    clear_refund_mark(
      socket,
      &Billing.dismiss_unrecorded_refund(&1, key),
      "billing.unrecorded_refund_dismissed"
    )
  end

  defp clear_refund_mark(socket, clear, action) do
    invoice = socket.assigns.invoice

    case LockWait.short(fn -> clear.(invoice) end) do
      {:ok, _invoice, cleared} ->
        if cleared, do: log_refund_mark_cleared(socket, invoice, cleared, action)

        {:noreply,
         socket
         |> reload_invoice()
         |> put_flash(:info, gettext("Cleared: the invoice can be refunded again."))}

      {:error, reason} ->
        {:noreply, socket |> reload_invoice() |> put_flash(:error, Errors.message(reason))}
    end
  end

  defp log_refund_mark_cleared(socket, invoice, cleared, action) do
    Activity.log(action,
      actor_uuid: actor_uuid(socket),
      actor_role: actor_role(socket),
      resource_type: "invoice",
      resource_uuid: invoice.uuid,
      metadata: %{
        "invoice_number" => invoice.invoice_number,
        "amount" => cleared["amount"],
        "currency" => cleared["currency"],
        "provider" => cleared["provider"]
      }
    )
  end

  def confirm_no_payment(socket) do
    invoice = socket.assigns.invoice

    case LockWait.short(fn -> Billing.confirm_no_payment_taken(invoice) end) do
      {:ok, cleared} ->
        Activity.log("billing.payment_uncertain_cleared",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          metadata: %{"invoice_number" => invoice.invoice_number}
        )

        Helpers.log_void_on_clearing(socket, invoice, cleared)

        {:noreply,
         socket
         |> reload_invoice()
         |> put_flash(
           :info,
           Helpers.ending_cleared_message(cleared) ||
             gettext("Cleared: the invoice can be paid or charged again.")
         )}

      {:error, reason} ->
        {:noreply, socket |> reload_invoice() |> put_flash(:error, Errors.message(reason))}
    end
  end

  def generate_receipt(socket) do
    case Billing.generate_receipt(socket.assigns.invoice) do
      {:ok, invoice} ->
        Activity.log("billing.receipt_generated",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          metadata: %{
            "invoice_number" => invoice.invoice_number,
            "receipt_number" => invoice.receipt_number
          }
        )

        {:noreply,
         socket
         |> Phoenix.Component.assign(:invoice, invoice)
         |> put_flash(
           :info,
           gettext("Receipt generated: %{number}", number: invoice.receipt_number)
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> reload_invoice()
         |> put_flash(
           :error,
           gettext("Failed to generate receipt: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  def trash_invoice(socket) do
    actor_uuid = actor_uuid(socket)

    case LockWait.short(fn ->
           Billing.trash_invoice(socket.assigns.invoice, actor_uuid: actor_uuid)
         end) do
      {:ok, invoice} ->
        Activity.log("billing.invoice_trashed",
          actor_uuid: actor_uuid,
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          metadata: %{"invoice_number" => invoice.invoice_number, "status" => invoice.status}
        )

        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_trash_modal, false)
         |> put_flash(:info, gettext("Invoice moved to the trash"))}

      {:error, reason} ->
        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_trash_modal, false)
         |> put_flash(
           :error,
           gettext("Failed to move the invoice to the trash: %{reason}",
             reason: Errors.message(reason)
           )
         )}
    end
  end

  def restore_invoice(socket) do
    case Billing.restore_invoice(socket.assigns.invoice) do
      {:ok, invoice} ->
        Activity.log("billing.invoice_restored",
          actor_uuid: actor_uuid(socket),
          actor_role: actor_role(socket),
          resource_type: "invoice",
          resource_uuid: invoice.uuid,
          metadata: %{"invoice_number" => invoice.invoice_number, "status" => invoice.status}
        )

        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_restore_modal, false)
         |> put_flash(:info, gettext("Invoice restored from the trash"))}

      {:error, reason} ->
        {:noreply,
         socket
         |> reload_invoice()
         |> Phoenix.Component.assign(:show_restore_modal, false)
         |> put_flash(
           :error,
           gettext("Failed to restore the invoice: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  # Private helpers

  # A charge being asked about can take hours to settle: say until when, as the page
  # does, not "in a minute".
  defp void_failure(:subscription_busy = reason, invoice) do
    mark = invoice && Invoice.payment_uncertain(invoice)

    case SubscriptionCharge.resend_until(mark) do
      nil ->
        gettext("Failed to void invoice: %{reason}", reason: Errors.message(reason))

      until ->
        gettext(
          "The payment provider has not answered the last charge: the invoice can be voided after %{time}, or sooner if the charge is settled first.",
          time: Helpers.shown_time(until)
        )
    end
  end

  defp void_failure(reason, _invoice),
    do: gettext("Failed to void invoice: %{reason}", reason: Errors.message(reason))

  defp actor_uuid(socket), do: Activity.actor_uuid(socket)
  defp actor_role(socket), do: Activity.actor_role(socket)

  defp reload_invoice(socket) do
    invoice = socket.assigns.invoice
    updated_invoice = Billing.get_invoice(invoice.uuid, preload: [:order, :transactions, :user])
    transactions = Billing.list_invoice_transactions(invoice.uuid)

    socket
    |> Phoenix.Component.assign(:invoice, updated_invoice)
    |> Phoenix.Component.assign(:transactions, transactions)
    |> Phoenix.Component.assign(:trashed_by, trashed_by_email(updated_invoice))
    |> Phoenix.Component.assign(:subscription_end, Helpers.subscription_end(updated_invoice))
  end

  defp update_transaction_in_list(transactions, updated_transaction) do
    Enum.map(transactions, fn t ->
      if t.uuid == updated_transaction.uuid, do: updated_transaction, else: t
    end)
  end

  # The record-level operation (status change, send-history entry) behind
  # `subject` already committed by the time this runs regardless of
  # `email_result` — that part is real and done, so it's never reported
  # as a failure. Only the wording changes based on whether the customer
  # was actually emailed: B003 found that `do_send_invoice/3` and its
  # three siblings used to silently discard this outcome entirely, so
  # the flash always claimed "sent to <email>" even when
  # phoenix_kit_emails wasn't installed and nothing went out.
  defp send_email_flash(subject, email, email_result) do
    case email_result do
      {:error, :emails_module_not_installed} ->
        {:warning, not_emailed_text(subject)}

      {:error, reason} ->
        {:warning, email_failed_text(subject, Errors.message(reason))}

      :skipped ->
        {:info, saved_text(subject)}

      _ ->
        {:info, sent_text(subject, email)}
    end
  end

  # One whole message per document, rather than a translated noun spliced
  # into a shared sentence: the verb and adjective agree with the noun in
  # several of the module's languages.
  defp not_emailed_text(:invoice),
    do: gettext("Invoice saved, but no email was sent — the emails module isn't installed")

  defp not_emailed_text(:receipt),
    do: gettext("Receipt saved, but no email was sent — the emails module isn't installed")

  defp not_emailed_text(:credit_note),
    do: gettext("Credit note saved, but no email was sent — the emails module isn't installed")

  defp not_emailed_text(:payment_confirmation),
    do:
      gettext(
        "Payment confirmation saved, but no email was sent — the emails module isn't installed"
      )

  defp email_failed_text(:invoice, reason),
    do: gettext("Invoice saved, but the email failed: %{reason}", reason: reason)

  defp email_failed_text(:receipt, reason),
    do: gettext("Receipt saved, but the email failed: %{reason}", reason: reason)

  defp email_failed_text(:credit_note, reason),
    do: gettext("Credit note saved, but the email failed: %{reason}", reason: reason)

  defp email_failed_text(:payment_confirmation, reason),
    do: gettext("Payment confirmation saved, but the email failed: %{reason}", reason: reason)

  defp saved_text(:invoice), do: gettext("Invoice saved (no email requested)")
  defp saved_text(:receipt), do: gettext("Receipt saved (no email requested)")
  defp saved_text(:credit_note), do: gettext("Credit note saved (no email requested)")

  defp saved_text(:payment_confirmation),
    do: gettext("Payment confirmation saved (no email requested)")

  defp sent_text(:invoice, email), do: gettext("Invoice sent to %{email}", email: email)
  defp sent_text(:receipt, email), do: gettext("Receipt sent to %{email}", email: email)
  defp sent_text(:credit_note, email), do: gettext("Credit note sent to %{email}", email: email)

  defp sent_text(:payment_confirmation, email),
    do: gettext("Payment confirmation sent to %{email}", email: email)
end
