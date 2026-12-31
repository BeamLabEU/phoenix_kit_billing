defmodule PhoenixKitBilling.Notifications do
  @moduledoc """
  Billing notifications: who hears about an invoice or a payment, and when.

  Sends go through core's notification layer, so each recipient's own
  per-type preferences and delivery channels (in-app inbox, email,
  Telegram, digest cadence) apply. This module only decides the audience
  and the copy.

  ## Recipients

  `admin_recipients/1` unions three sources, because no single one is
  complete:

    * holders of the relevant permission key (`users_with_permission/1`)
    * **Owner-role holders**, whose access is implicit and who therefore
      have no permission rows at all
    * holders of the `"*"` superadmin key, likewise absent from a
      key-specific query

  A resolver that queried only the first would miss the primary operator
  of a default install — the person most likely to want the notification.

  ## Money copy carries no PII

  Notification text names an invoice or order NUMBER and an amount, never
  a customer name, address or email: a notification lands in someone's
  inbox and can be routed onward to email or Telegram.

  ## Failure is never fatal

  Every send is wrapped. A notification reports a committed fact — a
  payment that has been recorded, an invoice that has been issued — and
  must never be able to undo it.
  """

  require Logger

  alias PhoenixKit.Notifications
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Permissions
  alias PhoenixKit.Users.Roles
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling.CheckoutClosing
  alias PhoenixKitBilling.LogBrief
  alias PhoenixKitBilling.Paths

  alias PhoenixKitBilling.{Invoice, InvoiceLinks}

  @invoice_issued_action "billing.invoice_issued"
  @payment_received_action "billing.payment_received"
  @payment_failed_action "billing.payment_failed"
  @customer_invoice_action "billing.your_invoice_issued"
  @customer_payment_action "billing.your_payment_received"

  @doc """
  An invoice was issued: tells billing operators, and the customer. Sent when an
  operator sends the invoice, and by the renewal of a subscription that has no payment
  method, whose customer pays by invoice.

  Separate sub-types, so an operator muting the invoice firehose does not
  also silence their own receipts.
  """
  def invoice_issued(invoice) do
    safely(fn ->
      notify_admins(
        "billing.manage_invoices",
        @invoice_issued_action,
        "Invoice #{number(invoice)} issued — #{amount(invoice)}",
        "hero-document-text",
        Routes.path("/admin/billing/invoices")
      )

      notify_customer(
        invoice,
        @customer_invoice_action,
        "Invoice #{number(invoice)} is ready — #{amount(invoice)}",
        "hero-document-text"
      )
    end)
  end

  @doc """
  A payment was recorded against an invoice.

  `paid` is the amount actually recorded. It matters: quoting the invoice
  total on a PARTIAL payment tells an operator 500 arrived when 50 did.
  Falls back to the invoice total when a caller has no amount to hand.
  """
  def payment_received(invoice, paid \\ nil) do
    safely(fn ->
      notify_admins(
        "billing.manage_invoices",
        @payment_received_action,
        "Payment received for #{number(invoice)} — #{paid_amount(invoice, paid)}",
        "hero-banknotes",
        Routes.path("/admin/billing/invoices")
      )

      notify_customer(
        invoice,
        @customer_payment_action,
        "We received your payment for #{number(invoice)}",
        "hero-check-circle"
      )
    end)
  end

  @doc """
  A payment attempt failed.

  Admin-only: the customer already saw the failure in the checkout flow,
  and a second channel telling them their card was declined is noise at
  best. Operators need it, because a failed payment is work.

  The reason `:invoice_void` is a payment the provider CONFIRMED for an
  invoice that was voided meanwhile: it was not recorded and needs refunding
  at the provider. `:currency_mismatch`, `:second_payment` and
  `:exceeds_remaining` are payments the provider confirmed and billing did not
  book (`Invoice.unbooked_payments/1`), and `:payment_uncertain` a charge that may
  have gone through (`Invoice.payment_uncertain/1`). `:checkout_not_closed` is an
  open checkout session that could not be closed after money came in another way,
  and `:paid_through_page` one paid through although the invoice is paid already.
  `:subscription_ended` is a payment that was recorded, for an invoice of a
  subscription that had ended: it is to be refunded at the provider.
  These link to the invoice.
  """
  def payment_failed(invoice, reason) do
    safely(fn ->
      notify_admins(
        "billing.manage_invoices",
        @payment_failed_action,
        payment_failed_text(invoice, reason),
        "hero-exclamation-triangle",
        payment_failed_link(invoice, reason)
      )
    end)
  end

  # A charge on a void invoice is worked on that invoice: it lists the charge. So are
  # the payments held there and a charge that may have gone through.
  @on_invoice [
    :invoice_void,
    :currency_mismatch,
    :second_payment,
    :exceeds_remaining,
    :not_recorded,
    :payment_uncertain,
    :checkout_not_closed,
    :paid_through_page,
    :subscription_ended
  ]

  defp payment_failed_link(%{uuid: uuid}, reason) when is_binary(uuid) and reason in @on_invoice,
    do: Paths.invoice_detail(uuid)

  defp payment_failed_link(_invoice, _reason), do: Routes.path("/admin/billing/invoices")

  defp payment_failed_text(invoice, :invoice_void) do
    "A payment arrived for void invoice #{number(invoice)} and was not recorded - " <>
      "refund it at the payment provider"
  end

  defp payment_failed_text(invoice, :currency_mismatch) do
    "A payment for #{number(invoice)} arrived in another currency than the invoice's " <>
      "and was held for review: refund it at the payment provider or record it by hand"
  end

  defp payment_failed_text(invoice, :second_payment) do
    "Second payment received on paid invoice #{number(invoice)}: refund it at the " <>
      "payment provider"
  end

  defp payment_failed_text(invoice, :exceeds_remaining) do
    "A payment for #{number(invoice)} was more than was left to pay and was held for " <>
      "review: refund it at the payment provider or record it by hand"
  end

  defp payment_failed_text(invoice, :not_recorded) do
    "A payment for #{number(invoice)} was taken but could not be recorded: record it by " <>
      "hand or refund it at the payment provider"
  end

  defp payment_failed_text(invoice, :checkout_not_closed) do
    "The open checkout of #{number(invoice)} could not be closed at the payment " <>
      "provider: the customer may still be able to pay through it"
  end

  defp payment_failed_text(invoice, :subscription_ended) do
    "A payment for #{number(invoice)} arrived after its subscription had ended: refund " <>
      "it at the payment provider"
  end

  defp payment_failed_text(invoice, :paid_through_page) do
    "#{number(invoice)} is paid, and its payment page was also paid through: if that " <>
      "is a different payment, refund it at the payment provider"
  end

  defp payment_failed_text(invoice, :payment_uncertain) do
    flag = invoice.metadata["payment_uncertain"]

    cond do
      CheckoutClosing.unanswered?(flag) ->
        "The checkout of #{number(invoice)} may have been paid: the payment provider " <>
          "could not be asked in time. Check the provider before charging again"

      CheckoutClosing.completed?(flag) ->
        "The payment page of #{number(invoice)} was paid through and the payment has " <>
          "not arrived: look up its checkout session at the payment provider"

      true ->
        "The last charge for #{number(invoice)} may have gone through at the payment " <>
          "provider: check the provider before charging again"
    end
  end

  defp payment_failed_text(invoice, {:not_charged, reason}),
    do: payment_failed_text(invoice, reason)

  defp payment_failed_text(invoice, {:charge_not_attempted, reason}),
    do: payment_failed_text(invoice, reason)

  defp payment_failed_text(invoice, reason),
    do: "Payment failed for #{number(invoice)}: #{truncate(failure(reason), 100)}"

  # A provider's reply can hold what the buyer typed, so only its codes are named,
  # as in the log.
  defp failure(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure(text) when is_binary(text), do: "see the payment provider for the reason"
  defp failure(reason), do: LogBrief.brief(reason)

  defp notify_admins(permission_key, action, text, icon, link) do
    Notifications.create_many(admin_recipients(permission_key), %{
      action: action,
      text: text,
      icon: icon,
      link: link
    })
  end

  # Only a real, confirmed account gets an in-app notification: a guest
  # placeholder user's channel is the transactional email, and sending both
  # would double-message someone who has not confirmed an address.
  defp notify_customer(%{user_uuid: nil}, _action, _text, _icon), do: :ok

  defp notify_customer(%{user_uuid: user_uuid} = record, action, text, icon) do
    case Auth.get_user(user_uuid) do
      %{confirmed_at: confirmed} when not is_nil(confirmed) ->
        Notifications.create(%{
          recipient_uuid: user_uuid,
          action: action,
          text: text,
          icon: icon,
          link: customer_link(record)
        })

      _unconfirmed_or_missing ->
        :ok
    end
  end

  defp notify_customer(_record, _action, _text, _icon), do: :ok

  # `/dashboard/billing-orders` is what this module actually registers, via
  # `:dashboard_orders`'s own `:live_view` in `user_dashboard_tabs/0`.
  # `/dashboard/orders` is core-reserved for `phoenix_kit_ecommerce`'s own
  # (separate) orders screen — see the hardcoded
  # `authenticated_live_routes/0`/`authenticated_live_locale_routes/0` blocks
  # in `deps/phoenix_kit/lib/phoenix_kit_web/integration.ex` — and must never
  # be reused here: on a host with both modules installed it would collide
  # with, or silently shadow, the ecommerce module's own UI over the same
  # underlying `PhoenixKitBilling.Order` data.
  #
  # That page lists an invoice under its order. An invoice of no order (a
  # subscription's) is not on it, so it is linked as its e-mail links it: to its signed
  # payment page, where the customer can read it and pay.
  defp customer_link(%Invoice{order_uuid: nil} = invoice) do
    if InvoiceLinks.available?(), do: InvoiceLinks.pay_path(invoice), else: Paths.user_orders()
  end

  defp customer_link(_record), do: Paths.user_orders()

  @doc """
  Everyone who should hear about billing operations: holders of `key`,
  unioned with Owner-role holders and `"*"` superadmins.
  """
  def admin_recipients(key) do
    (Permissions.users_with_permission(key) ++
       Permissions.users_with_permission("*") ++
       Roles.users_with_role("Owner"))
    |> Enum.map(&user_uuid/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  rescue
    error ->
      Logger.warning("[Billing] could not resolve notification recipients: #{inspect(error)}")
      []
  end

  defp user_uuid(%{uuid: uuid}), do: uuid
  defp user_uuid(%{user_uuid: uuid}), do: uuid
  defp user_uuid(uuid) when is_binary(uuid), do: uuid
  defp user_uuid(_), do: nil

  defp number(%{invoice_number: n}) when is_binary(n), do: n
  defp number(%{order_number: n}) when is_binary(n), do: n
  defp number(_), do: ""

  defp amount(%{total: total, currency: currency}) when not is_nil(total) do
    "#{Decimal.round(total, 2)} #{currency}"
  end

  defp amount(_), do: ""

  defp paid_amount(%{currency: currency}, %Decimal{} = paid),
    do: "#{Decimal.round(paid, 2)} #{currency}"

  defp paid_amount(invoice, _paid), do: amount(invoice)

  # String.slice/2, not binary_part/3: cutting on a byte boundary can yield an
  # invalid UTF-8 string, which Postgres and the JSON encoder both reject.
  defp truncate(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max) <> "…", else: text
  end

  # A notification must never take down the thing it is reporting on.
  defp safely(fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.warning("[Billing] notification failed: #{inspect(error)}")
      :ok
  catch
    kind, value ->
      Logger.warning("[Billing] notification failed: #{inspect(kind)} #{inspect(value)}")
      :ok
  end
end
