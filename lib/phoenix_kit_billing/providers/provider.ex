defmodule PhoenixKitBilling.Providers.Provider do
  @moduledoc """
  Behaviour for payment providers.

  Defines a unified interface for all payment systems (Stripe, PayPal, Razorpay).
  Each provider implements this behaviour to handle payments, refunds, and webhooks.

  ## Provider Architecture

  PhoenixKit uses Internal Subscription Control - subscriptions are managed
  in our database, not by providers. Providers only handle:
  - One-time payments (checkout sessions)
  - Saving payment methods for recurring billing
  - Charging saved payment methods
  - Processing refunds

  ## Hosted Checkout Flow

      1. User clicks "Pay with Stripe" on invoice
      2. Backend calls create_checkout_session/2
      3. User redirected to provider's checkout page
      4. Provider processes payment
      5. Provider sends webhook
      6. WebhookProcessor updates invoice status

  ## Implementation Example

      defmodule PhoenixKitBilling.Providers.Stripe do
        @behaviour PhoenixKitBilling.Providers.Provider

        @impl true
        def provider_name, do: :stripe

        @impl true
        def available? do
          config = get_config()
          config && config.enabled && config.api_key
        end

        @impl true
        def create_checkout_session(invoice, opts) do
          # Implementation
        end
        # ... other callbacks
      end
  """

  alias PhoenixKitBilling.Providers.Types.{
    ChargeResult,
    CheckoutSession,
    PaymentMethodInfo,
    RefundResult,
    SetupSession,
    WebhookEventData
  }

  @type checkout_session :: CheckoutSession.t()
  @type setup_session :: SetupSession.t()
  @type webhook_event :: WebhookEventData.t()
  @type payment_method :: PaymentMethodInfo.t()
  @type charge_result :: ChargeResult.t()
  @type refund_result :: RefundResult.t()

  @doc """
  Returns the provider name as an atom.

  ## Examples

      iex> Stripe.provider_name()
      :stripe

      iex> PayPal.provider_name()
      :paypal
  """
  @callback provider_name() :: atom()

  @doc """
  Checks if the provider is configured and available for use.

  Returns `true` if:
  - Provider is enabled in settings
  - API credentials are configured
  - Provider passed verification (if applicable)

  ## Examples

      iex> Stripe.available?()
      true
  """
  @callback available?() :: boolean()

  @doc """
  Creates a checkout session for one-time payment.

  This is used for paying invoices. The user is redirected to the
  provider's hosted checkout page where they enter payment details.

  ## Parameters

  - `invoice` - The invoice to pay (must include amount, currency, line_items —
    a missing `invoice.currency` makes implementations raise `ArgumentError`
    rather than defaulting it, §7.1)
  - `opts` - Options:
    - `:success_url` - URL to redirect after successful payment
    - `:cancel_url` - URL to redirect if user cancels
    - `:save_payment_method` - Whether to save card for future use (default: false)

  ## Returns

  - `{:ok, checkout_session}` - Session created, redirect user to `session.url`
  - `{:error, reason}` - Failed to create session
  """
  @callback create_checkout_session(invoice :: map(), opts :: keyword()) ::
              {:ok, checkout_session()} | {:error, term()}

  @doc """
  Creates a setup session to save a payment method without charging.

  Used when a user wants to add a payment method for future subscriptions
  without making an immediate payment.

  ## Parameters

  - `user` - The user to save payment method for
  - `opts` - Options:
    - `:success_url` - URL to redirect after success
    - `:cancel_url` - URL to redirect if user cancels

  ## Returns

  - `{:ok, setup_session}` - Session created
  - `{:error, reason}` - Failed to create session
  """
  @callback create_setup_session(user :: map(), opts :: keyword()) ::
              {:ok, setup_session()} | {:error, term()}

  @doc """
  Charges a saved payment method.

  Used for subscription renewals. The payment method was previously
  saved during checkout or setup session.

  ## Parameters

  - `payment_method` - The saved payment method record
  - `amount` - Amount to charge (Decimal)
  - `opts` - Options:
    - `:currency` - Currency code, REQUIRED — implementations raise
      (`KeyError`) rather than defaulting it (§7.1)
    - `:description` - Description for the charge
    - `:invoice_uuid` - Associated invoice UUID
    - `:idempotency_key` - Repeats a charge instead of making a second one, where the
      provider supports it (Stripe). Others ignore it
    - `:metadata` - Additional metadata

  ## Returns

  - `{:ok, charge_result}` - Charge successful
  - `{:error, :card_declined}` - Card was declined
  - `{:error, :payment_method_expired}` - Payment method expired
  - `{:error, {:outcome_unknown, reason}}` - from a provider that honours
    `:idempotency_key`: no telling whether the money moved (no answer, a server error,
    no final status). The same request under the same key may be sent again
  - `{:error, {:outcome_unknown, :idempotency_key_reused}}` - the provider holds the
    key for a request with other parameters (Stripe). No repeat says what came of
    that one, so it must not be sent again: someone has to check at the provider
  - `{:error, reason}` - Other error
  """
  @callback charge_payment_method(
              payment_method :: map(),
              amount :: Decimal.t(),
              opts :: keyword()
            ) :: {:ok, charge_result()} | {:error, term()}

  @doc """
  Verifies webhook signature to ensure request is from the provider.

  ## Parameters

  - `payload` - Raw request body as binary
  - `signature` - Signature from request headers
  - `secret` - Webhook secret for this provider

  ## Returns

  - `:ok` - Signature is valid
  - `{:error, :invalid_signature}` - Signature verification failed
  """
  @callback verify_webhook_signature(
              payload :: binary(),
              signature :: String.t(),
              secret :: String.t()
            ) :: :ok | {:error, :invalid_signature}

  @doc """
  Handles and normalizes a webhook event payload.

  Converts provider-specific event format to a normalized format
  that can be processed by WebhookProcessor.

  ## Parameters

  - `payload` - Decoded JSON payload from webhook

  ## Returns

  - `{:ok, webhook_event}` - Event parsed successfully
  - `{:error, :unknown_event}` - Event type not recognized
  - `{:error, reason}` - Failed to parse event
  """
  @callback handle_webhook_event(payload :: map()) ::
              {:ok, webhook_event()} | {:error, term()}

  @doc """
  Creates a refund for a transaction.

  ## Parameters

  - `provider_transaction_id` - The provider's transaction/charge ID
  - `amount` - Amount to refund (Decimal, nil for full refund)
  - `opts` - Options:
    - `:currency` - Currency code, required only where a partial `amount`
      is given (a full refund needs none); implementations raise rather
      than defaulting it when it IS needed (§7.1)
    - `:reason` - Reason for refund
    - `:metadata` - Additional metadata

  ## Returns

  - `{:ok, refund_result}` - Refund created
  - `{:error, :already_refunded}` - Transaction already refunded
  - `{:error, {:outcome_unknown, reason}}` - no telling whether the refund was made
    (no answer, a server error): the request is not repeated blindly
  - `{:error, :refund_failed_use_new_key}` - the refund made under this key failed
    and keeps it: nothing is on the way, only another key asks again
  - `{:error, reason}` - refused: no money moved
  """
  @callback create_refund(
              provider_transaction_id :: String.t(),
              amount :: Decimal.t() | nil,
              opts :: keyword()
            ) :: {:ok, refund_result()} | {:error, term()}

  @doc """
  Gets details of a saved payment method.

  ## Parameters

  - `provider_payment_method_id` - The provider's payment method ID

  ## Returns

  - `{:ok, payment_method}` - Payment method details
  - `{:error, :not_found}` - Payment method not found
  - `{:error, reason}` - Failed to get details
  """
  @callback get_payment_method_details(provider_payment_method_id :: String.t()) ::
              {:ok, payment_method()} | {:error, term()}

  @doc """
  Detaches/removes a saved payment method from the provider.

  ## Parameters

  - `provider_payment_method_id` - The provider's payment method ID

  ## Returns

  - `:ok` - Payment method removed
  - `{:error, :not_found}` - Payment method not found
  - `{:error, reason}` - Failed to remove
  """
  @callback detach_payment_method(provider_payment_method_id :: String.t()) ::
              :ok | {:error, term()}

  @doc """
  Closes a hosted checkout session so it can no longer be paid.

  Called by `PhoenixKitBilling.void_invoice/3` before it voids an invoice that has
  a checkout session recorded on it: a session left open would let the customer
  pay a void invoice.

  ## Returns

  - `:ok` - The session is closed (or had already expired)
  - `{:error, :checkout_completed}` - The customer already paid through it; the
    payment is on its way and the invoice must not be voided
  - `{:error, :checkout_not_found}` - The provider does not know the session (its
    keys or account may have changed). That does not say it was not paid: a void is
    refused and a charge waits while a payment through it may still be reported
  - `{:error, reason}` - The session could not be closed

  Optional: a provider without it is treated as one whose sessions cannot be
  closed, and the void goes ahead (a payment that lands on the void invoice
  anyway is kept on its void trail for a refund).
  """
  @callback expire_checkout_session(session_id :: String.t()) :: :ok | {:error, term()}

  @doc """
  What the provider has refunded on a payment so far: its own running total, read
  back from the provider.

  Called by the webhook processor after a refund failed and was put back on its
  invoice, so the ledger matches the provider even when a replacement refund was
  reported (and skipped as already booked) before the failure arrived. Also asked
  before an admin's word that a refund did not go through is taken.

  `payment_id` is the id billing recorded the payment under (a charge or a
  payment intent). Returns `{:ok, %{amount_refunded_total: minor_units, currency:
  code}}` or `{:error, reason}`.

  Optional: a provider that reports refunds one at a time has no running total.
  """
  @callback refunded_total(payment_id :: String.t()) ::
              {:ok, %{amount_refunded_total: non_neg_integer(), currency: String.t()}}
              | {:error, term()}

  @doc """
  `refunded_total/1` for a caller that knows what the payment was made in:
  `assumed_currency` stands in when the provider's record names none.

  Optional: only for a provider whose payment record may have no currency.
  """
  @callback refunded_total(payment_id :: String.t(), assumed_currency :: String.t() | nil) ::
              {:ok, %{amount_refunded_total: non_neg_integer(), currency: String.t()}}
              | {:error, term()}

  @doc """
  Whether the refund sent under `idempotency_key` for `payment_id` was made. Asked
  before an admin's word that it was not is taken.

  Optional: for a provider without `refunded_total/1` that lists a payment's refunds.
  """
  @callback refund_made?(payment_id :: String.t(), idempotency_key :: String.t()) ::
              {:ok, boolean()} | {:error, term()}

  @doc """
  Whether `expire_checkout_session/1` could ever close this session. Answered without
  the provider's keys, so a session that cannot be closed reads the same with the
  provider switched off.

  Optional: without it every session of a provider that closes them is closable.
  """
  @callback closable_checkout_session?(session_id :: String.t()) :: boolean()

  @optional_callbacks detach_payment_method: 1,
                      closable_checkout_session?: 1,
                      expire_checkout_session: 1,
                      refunded_total: 1,
                      refunded_total: 2,
                      refund_made?: 2
end
