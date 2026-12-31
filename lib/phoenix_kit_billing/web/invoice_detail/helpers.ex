defmodule PhoenixKitBilling.Web.InvoiceDetail.Helpers do
  @moduledoc """
  Helper functions for the invoice detail LiveView.

  Contains timeline building, history parsing, formatting,
  and other template-callable utilities.
  """

  use Gettext, backend: PhoenixKitBilling.Gettext

  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.Subscription
  alias PhoenixKitBilling.Web.InvoiceDetail.TimelineEvent

  @doc """
  `:ended` when the invoice's subscription is cancelled, `:ending` when it is set to
  cancel at the period end, `nil` otherwise: neither is charged again.
  """
  def subscription_end(%{subscription_uuid: uuid}) when is_binary(uuid) do
    case Billing.get_subscription(uuid) do
      %{status: "cancelled"} -> :ended
      %Subscription{} = subscription -> if Subscription.cancelling?(subscription), do: :ending
      nil -> nil
    end
  end

  def subscription_end(_invoice), do: nil

  @doc """
  What to say after "no payment was taken" when nothing will charge the invoice:
  `nil` when the usual message holds.
  """
  def ending_cleared_message(invoice) do
    case {subscription_end(invoice), invoice.status} do
      {nil, _} ->
        nil

      {:ended, "void"} ->
        gettext("Cleared: the subscription has ended, so the invoice is voided.")

      {:ended, _} ->
        gettext(
          "Cleared: the subscription has ended, but the invoice could not be voided and is still open."
        )

      {:ending, _} ->
        gettext("Cleared: the invoice is not charged again, the subscription is set to cancel.")
    end
  end

  @doc """
  The activity row for the void that "no payment was taken" made of an ended
  subscription's invoice.
  """
  def log_void_on_clearing(socket, %{status: before}, %{status: "void"} = voided)
      when before != "void" do
    Activity.log("billing.invoice_voided",
      actor_uuid: Activity.actor_uuid(socket),
      actor_role: Activity.actor_role(socket),
      resource_type: "invoice",
      resource_uuid: voided.uuid,
      metadata: %{"invoice_number" => voided.invoice_number, "status" => voided.status}
    )
  end

  def log_void_on_clearing(_socket, _before, _cleared), do: :ok

  @doc """
  Gets the default email address from invoice billing details or user.
  """
  def get_default_email(invoice) do
    cond do
      invoice.billing_details["email"] -> invoice.billing_details["email"]
      invoice.user -> invoice.user.email
      true -> ""
    end
  end

  @doc """
  Gets send history from invoice metadata.
  """
  def get_send_history(invoice) do
    case invoice.metadata do
      %{"send_history" => history} when is_list(history) -> history
      _ -> []
    end
  end

  @doc """
  Gets receipt send history from invoice receipt_data.
  """
  def get_receipt_send_history(invoice) do
    case invoice.receipt_data do
      %{"send_history" => history} when is_list(history) -> history
      _ -> []
    end
  end

  @doc """
  Gets credit note send history from transaction metadata.
  """
  def get_credit_note_send_history(transaction) do
    case transaction.metadata do
      %{"credit_note_send_history" => history} when is_list(history) -> history
      _ -> []
    end
  end

  @doc """
  Parses ISO8601 datetime string to DateTime.
  """
  def parse_datetime(nil), do: nil

  def parse_datetime(datetime_string) when is_binary(datetime_string) do
    case DateTime.from_iso8601(datetime_string) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  def parse_datetime(datetime), do: datetime

  @doc """
  Builds a sorted timeline of all invoice events.
  Returns a list of `%TimelineEvent{}` structs sorted by datetime.
  """
  def build_timeline_events(invoice, transactions) do
    events = []

    # 1. Created event
    events = [%TimelineEvent{type: :created, datetime: invoice.inserted_at} | events]

    # 2. Invoice sent events
    invoice_sends =
      get_send_history(invoice)
      |> Enum.map(fn entry ->
        %TimelineEvent{
          type: :invoice_sent,
          datetime: parse_datetime(entry["sent_at"]),
          data: entry
        }
      end)

    events = events ++ invoice_sends

    # Fallback for old invoices without send_history
    events =
      if invoice.sent_at && Enum.empty?(get_send_history(invoice)) do
        [%TimelineEvent{type: :invoice_sent_legacy, datetime: invoice.sent_at} | events]
      else
        events
      end

    # 3. Payment transactions (positive amounts)
    payment_events =
      transactions
      |> Enum.filter(&Decimal.positive?(&1.amount))
      |> Enum.map(fn txn ->
        %TimelineEvent{type: :payment, datetime: txn.inserted_at, data: txn}
      end)

    events = events ++ payment_events

    # 4. Paid event (when fully paid)
    events =
      if invoice.paid_at do
        [%TimelineEvent{type: :paid, datetime: invoice.paid_at} | events]
      else
        events
      end

    # 5. Receipt generated
    events =
      if invoice.receipt_number do
        [
          %TimelineEvent{
            type: :receipt_generated,
            datetime: invoice.receipt_generated_at,
            data: invoice.receipt_number
          }
          | events
        ]
      else
        events
      end

    # 6. Receipt sent events
    receipt_sends =
      get_receipt_send_history(invoice)
      |> Enum.map(fn entry ->
        %TimelineEvent{
          type: :receipt_sent,
          datetime: parse_datetime(entry["sent_at"]),
          data: entry
        }
      end)

    events = events ++ receipt_sends

    # 7. Refund transactions and their credit note sends
    refund_events =
      transactions
      |> Enum.filter(&Decimal.negative?(&1.amount))
      |> Enum.flat_map(fn txn ->
        # Refund event itself
        refund_event = %TimelineEvent{type: :refund, datetime: txn.inserted_at, data: txn}

        # Credit note send events for this refund
        credit_note_sends =
          get_credit_note_send_history(txn)
          |> Enum.map(fn entry ->
            %TimelineEvent{
              type: :credit_note_sent,
              datetime: parse_datetime(entry["sent_at"]),
              data: Map.put(entry, "transaction", txn)
            }
          end)

        [refund_event | credit_note_sends]
      end)

    events = events ++ refund_events

    # 8. Voided event
    events =
      if invoice.voided_at do
        [%TimelineEvent{type: :voided, datetime: invoice.voided_at} | events]
      else
        events
      end

    # Sort by datetime (nil datetimes go to the end)
    events
    |> Enum.sort_by(
      fn event ->
        case event.datetime do
          nil -> {1, 0}
          dt -> {0, DateTime.to_unix(dt, :microsecond)}
        end
      end,
      :asc
    )
  end

  @doc """
  Checks if invoice is fully refunded: refunds took what was paid back to zero, the
  rule that voids it. Part of the total may never have been paid, so the total does
  not come into it.
  """
  def fully_refunded?(invoice, transactions) do
    Enum.any?(transactions, &Decimal.negative?(&1.amount)) and
      not Decimal.positive?(invoice.paid_amount)
  end

  @doc """
  The public payment link of a payable invoice, or nil when the invoice cannot be
  paid or no secret is there to sign the link with.
  """
  def pay_link(invoice) do
    if PhoenixKitBilling.Invoice.payable?(invoice) and
         PhoenixKitBilling.InvoiceLinks.available?(),
       do: PhoenixKitBilling.InvoiceLinks.pay_url(invoice)
  end

  @doc """
  What the refund dialog sends back through `provider`: the amount refundable at
  that provider on this invoice, or nil for a method that is not a provider with a
  payment on it (the refund is then only recorded).
  """
  def provider_refundable(invoice, method) do
    if method in Enum.map(PhoenixKitBilling.Providers.all_providers(), &Atom.to_string/1) do
      amount = PhoenixKitBilling.provider_refundable_amount(invoice, method)
      if Decimal.positive?(amount), do: amount
    end
  end

  @doc """
  What voiding does to the customer's open checkout, for the Void dialog:
  `{:closed, provider}` when the provider can close it, `{:left_open, provider}`
  when it cannot (it does not implement closing, or is not available now),
  `nil` when the invoice has no open checkout or holds money (a void of a
  paid invoice is refused, and closes nothing).
  """
  def void_checkout_note(invoice) do
    paid? = Decimal.positive?(invoice.paid_amount || Decimal.new(0))

    case not paid? && open_record(invoice, fn _ -> true end) do
      %{"provider" => provider, "provider_session_id" => id} when is_binary(provider) ->
        if PhoenixKitBilling.Providers.closes_checkout?(provider, id),
          do: {:closed, provider},
          else: {:left_open, provider}

      _ ->
        nil
    end
  end

  @doc """
  Whether voiding this invoice needs the admin to confirm a payment under review.
  One that holds money is refused whatever they say.
  """
  def void_needs_review?(invoice) do
    not Decimal.positive?(invoice.paid_amount || Decimal.new(0)) and
      PhoenixKitBilling.Invoice.payment_under_review?(invoice)
  end

  @doc """
  The provider of an open checkout that could not be closed after money came in, or
  nil.
  """
  def unclosed_checkout_provider(invoice) do
    case open_record(invoice, &Map.has_key?(&1, "close_failed_at")) do
      %{"provider" => provider} -> provider
      nil -> nil
    end
  end

  @doc "The checkout sessions the customer paid through, as the admin looks them up."
  def paid_sessions(invoice),
    do:
      invoice.metadata
      |> PhoenixKitBilling.CheckoutClosing.completed_sessions()
      |> Enum.join(", ")

  # The first recorded session that can still be paid and matches `which`.
  defp open_record(invoice, which) do
    invoice.metadata
    |> PhoenixKitBilling.CheckoutClosing.unclosed()
    |> Enum.find(fn record ->
      PhoenixKitBilling.open_checkout(%{"checkout" => record}) != nil and which.(record)
    end)
  end

  @doc """
  The most the refund dialog lets the admin enter, shown as its "Max:".

  `refundable` is what `provider_refundable/2` gave for the chosen method. A
  refund made at the provider is capped by what that provider can still
  refund (already bounded by the paid amount); a refund that is only
  recorded, or goes through a method with no provider (`refundable` is nil),
  is capped by the paid amount.
  """
  def refund_max(invoice, refundable, record_only?) do
    paid = invoice.paid_amount || Decimal.new(0)

    case not record_only? && refundable do
      %Decimal{} = refundable -> Decimal.min(paid, refundable)
      _ -> paid
    end
  end

  @doc "Why the outcome of an unresolved refund is not known."
  def refund_pending_reason(%{"state" => "not_recorded"}),
    do: gettext("The provider made it, but it could not be recorded on the invoice.")

  def refund_pending_reason(%{"state" => "sending"} = pending),
    do:
      gettext("The request was sent at %{time} and no answer has been noted.",
        time: shown_time(pending["last_sent_at"])
      )

  def refund_pending_reason(_pending),
    do: gettext("The provider did not say whether the refund was made.")

  @doc "A stored ISO 8601 time or a `DateTime`, in the site's format."
  def shown_time(%DateTime{} = at), do: UtilsDate.format_datetime_full_with_user_format(at)

  def shown_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> shown_time(time)
      _ -> at
    end
  end

  def shown_time(_at), do: "-"

  @doc """
  Formats payment method name for display.
  """
  def format_payment_method_name("bank"), do: "Bank Transfer"
  def format_payment_method_name("stripe"), do: "Stripe"
  def format_payment_method_name("paypal"), do: "PayPal"
  def format_payment_method_name("razorpay"), do: "Razorpay"
  def format_payment_method_name("everypay"), do: "EveryPay"
  def format_payment_method_name(other) when is_binary(other), do: String.capitalize(other)
  def format_payment_method_name(_), do: "Unknown"
end
