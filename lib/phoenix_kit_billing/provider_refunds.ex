defmodule PhoenixKitBilling.ProviderRefunds do
  @moduledoc """
  Refunds that move money: the refund is made at the payment provider that took
  the payment, then recorded in the ledger. Reached through
  `PhoenixKitBilling.refund_at_provider/3`.

  `PhoenixKitBilling.record_refund/3` only books a refund - it is for money
  returned some other way (a bank transfer). Before this module nothing in billing
  ever called `Providers.create_refund/4`: an operator who chose "Stripe" in the
  refund dialog booked a refund in the ledger, voided the invoice when it reached
  zero, and the customer never got the money back.

  ## Which payments are refunded

  The invoice's provider payments: positive ledger rows whose `payment_method` is a
  registered provider (`"stripe"`, `"paypal"`, ...) and that carry the provider's
  id for the payment. Newest first; `:provider` and `:transaction_uuid` narrow the
  choice. Each payment can give back what it took less the refunds already
  recorded against it - a refund names the payment it reversed in its
  `provider_data` (`"charge_id"`, `"payment_intent_id"`). One that names no
  payment (recorded by hand) is counted once, through the cap of the whole by the
  invoice's `paid_amount`, not against each payment; one the provider failed and
  billing put back (`reversed_by_uuid`) counts nowhere. (The refund webhooks
  reconcile a charge's running total more cautiously: there a refund recorded by
  hand counts against the charge, so that nothing is booked twice.)

  Without `:amount` everything refundable is refunded (one provider refund per
  payment). An amount is taken from the newest payments first, split across them
  when one does not cover it.

  ## Idempotency

  - Every provider call carries an idempotency key (Stripe's `Idempotency-Key`,
    PayPal's `PayPal-Request-Id`, Razorpay's `X-Refund-Idempotency` and the refund's
    `receipt`; EveryPay's API takes none, so a retry there after a lost answer is a
    second refund, which its report then books):
    `:idempotency_key` with the payment's uuid appended, or by default one made of
    the payment, the refunds already recorded against it and the amount. A retry
    made before the first is in the ledger - two concurrent clicks, a crash
    between the provider's answer and the ledger - gets the refund already made
    back, not a second one. A repeat AFTER the first was recorded is a new refund
    under the default key (what is recorded has changed, and so does a refund that
    failed and was put back); a caller that means
    "the same refund" passes its own `:idempotency_key`, as the admin dialog does
    (one per opening). Stripe keeps a key for 24 hours.
  - The ledger row is the refund's own id (`provider_transaction_id`), written under
    the invoice lock. A refund id already in the ledger is not booked again, and
    neither is a part the provider's refund webhook booked first (the webhook
    reconciles the charge's running total, so whichever lands second adds nothing).
    A refund Stripe answers a retry with (`Idempotent-Replayed`) was made before the
    retry, perhaps booked by the webhook in between: it is booked up to the charge's
    running total, read back from Stripe.

  ## A refund of unknown outcome

  Before the provider is asked, the invoice is marked with the refund
  (`metadata["refund_pending"]`, `Invoice.refund_pending/1`), committed, so a lost
  answer (`{:outcome_unknown, _}`) or a process that died leaves a trace. While the
  mark is there no other refund is made on the invoice (`:refund_unresolved`). The
  same amount asked again is that refund again: the same payment, under the key
  already sent - except at EveryPay, which takes no key, past PayPal's 45 days, and
  past Stripe's 24 hours unless the charge's running total shows nothing unbooked. The mark goes when
  the refund is on the ledger (from here, the provider's webhook, or recorded by
  hand under the same provider), when the provider refuses the request that made
  it or reports the refund failed, or when an admin checked at the provider
  (`PhoenixKitBilling.confirm_no_refund_made/2`; for a refund that was made and
  would not go on the ledger, `dismiss_unrecorded_refund/2`). A refusal of a repeat leaves it:
  it says nothing about the first. Inside the caller's transaction nothing is sent
  (`:in_transaction`): the mark would roll back with it.

  ## Results

  `{:ok, [result]}`, one per payment refunded, each
  `%{payment: Transaction.t(), refund: RefundResult.t(), transaction: Transaction.t() | nil}`
  (`transaction` is nil when the refund was already in the ledger), or:

  - `{:error, :invoice_trashed}` / `{:error, :invoice_not_found}`
  - `{:error, :currency_too_precise}` - the invoice's currency has more than two
    decimal places (BHD, KWD, ...), which the ledger's amounts cannot hold
  - `{:error, :no_provider_payments}` - nothing on the invoice was paid through a provider
  - `{:error, :already_refunded}` - the provider payments are refunded already
  - `{:error, :invalid_amount}` / `{:error, :exceeds_paid_amount}` /
    `{:error, :exceeds_refundable}` - an amount that does not fit
  - `{:error, :refund_unresolved}` / `{:error, :in_transaction}` - see above
  - `{:error, {:outcome_unknown, reason}}` - no telling whether the provider made it
  - `{:error, reason}` - the provider refused the first refund; nothing changed
  - `{:error, {:refunded_not_recorded, refund, reason}}` - the provider made the
    refund and the ledger insert failed: the refund webhook books it, or record it
    by hand with the refund's id
  - `{:error, {:partially_refunded, results, reason}}` - an earlier payment was
    refunded (and is in `results`), a later one failed
  """

  import Ecto.Query

  require Logger

  import PhoenixKitBilling.LogBrief

  alias PhoenixKit.RepoHelper
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, LockWait, Providers, Transaction}
  alias PhoenixKitBilling.Providers.MinorUnits
  alias PhoenixKitBilling.Providers.Types.RefundResult

  # Providers that answer a repeated key with the refund already made.
  @resend_safe ~w(stripe paypal razorpay)
  # Stripe keeps a key for 24 hours, PayPal for 45 days.
  @stripe_key_seconds 23 * 3600
  @paypal_key_seconds 44 * 86_400
  # A request younger than this may still be running.
  @in_flight_seconds 300

  @doc "See the moduledoc and `PhoenixKitBilling.refund_at_provider/3`."
  def refund(%Invoice{trashed_at: %DateTime{}}, _attrs, _admin_user),
    do: {:error, :invoice_trashed}

  def refund(%Invoice{uuid: uuid}, attrs, admin_user) do
    attrs = normalize_attrs(attrs)

    with :ok <- outside_transaction(),
         {:ok, invoice} <- fetch_refundable_invoice(uuid),
         :ok <- Billing.check_ledger_currency(invoice.currency),
         {:ok, plan, resent} <- what_to_send(invoice, attrs) do
      execute(invoice, plan, attrs, resent, admin_user)
    end
  end

  defp outside_transaction,
    do: if(repo().in_transaction?(), do: {:error, :in_transaction}, else: :ok)

  # `resent` is the key of the unresolved refund the request repeats, else nil.
  defp what_to_send(invoice, attrs) do
    case Invoice.refund_pending(invoice) do
      nil ->
        with {:ok, plan} <- fresh_plan(invoice, attrs), do: {:ok, plan, nil}

      pending ->
        with {:ok, leg} <- pending_leg(invoice, pending, attrs),
             do: {:ok, [leg], pending["key"]}
    end
  end

  defp fresh_plan(invoice, attrs) do
    with {:ok, payments} <- refundable_payments(invoice, attrs),
         do: plan(invoice, payments, attrs.amount)
  end

  # The unresolved refund, when this request asks for it again. The payment and the
  # amount are the ones sent: planning afresh could split them otherwise.
  defp pending_leg(invoice, pending, attrs) do
    amount = Decimal.new(pending["amount"])

    with true <- pending["provider"] in @resend_safe,
         true <- attrs.provider in [nil, pending["provider"]],
         true <- attrs.transaction_uuid in [nil, pending["payment_uuid"]],
         %Transaction{} = payment <- repo().get(Transaction, pending["payment_uuid"]),
         true <- same_amount?(invoice, attrs, payment, amount),
         :ok <- key_still_held(invoice, pending, payment) do
      {:ok, {payment, amount}}
    else
      _ -> {:error, :refund_unresolved}
    end
  end

  defp same_amount?(invoice, %{amount: nil} = attrs, payment, amount) do
    case fresh_plan(invoice, attrs) do
      {:ok, [{%{uuid: uuid}, take}]} -> uuid == payment.uuid and Decimal.equal?(take, amount)
      _ -> false
    end
  end

  defp same_amount?(_invoice, %{amount: %Decimal{} = asked}, _payment, amount),
    do: Decimal.equal?(asked, amount)

  defp same_amount?(_invoice, _attrs, _payment, _amount), do: false

  # Past the time Stripe keeps a key, the same key makes a new refund: only when the
  # charge holds nothing the ledger lacks.
  defp key_still_held(invoice, %{"provider" => "stripe"} = pending, payment) do
    with true <- age_seconds(pending) >= @stripe_key_seconds,
         {:ok, total} <- provider_refunded_total(payment, invoice.currency),
         :gt <- Decimal.compare(total, booked_on_payment(payment, refund_rows(invoice.uuid))) do
      :made
    else
      false -> :ok
      :unknown -> :unknown
      _nothing_unbooked -> :ok
    end
  end

  # PayPal has no running total to check against.
  defp key_still_held(_invoice, %{"provider" => "paypal"} = pending, _payment) do
    if age_seconds(pending) < @paypal_key_seconds, do: :ok, else: :expired
  end

  defp key_still_held(_invoice, _pending, _payment), do: :ok

  # An unreadable time is taken for a very old one.
  defp age_seconds(%{"at" => at}) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> DateTime.diff(DateTime.utc_now(), time)
      _ -> @paypal_key_seconds
    end
  end

  defp age_seconds(_pending), do: @paypal_key_seconds

  # ===========================================================================
  # The mark of an unresolved refund
  # ===========================================================================

  @doc false
  # See `PhoenixKitBilling.confirm_no_refund_made/2`: not for a request that may
  # still be running, nor for a refund the provider is known to have made.
  def confirm_not_made(invoice, key) do
    clear_checked(invoice, key, &(&1["state"] != "not_recorded" and not in_flight?(&1)))
  end

  @doc false
  # See `PhoenixKitBilling.dismiss_unrecorded_refund/2`.
  def dismiss_unrecorded(invoice, key),
    do: clear_checked(invoice, key, &(&1["state"] == "not_recorded"))

  # Clears the mark an admin saw (`key`), when `allowed?` of it.
  defp clear_checked(%Invoice{uuid: uuid}, key, allowed?) do
    with_locked(uuid, fn locked ->
      case Invoice.refund_pending(locked) do
        nil ->
          {:ok, locked, nil}

        %{"key" => ^key} = pending ->
          if allowed?.(pending),
            do: {:ok, drop_pending(locked), pending},
            else: {:error, :refund_unresolved}

        _another ->
          {:error, :refund_unresolved}
      end
    end)
  end

  @doc false
  # Whether an admin may be asked about the refund yet.
  def in_flight?(%{"state" => "sending"} = pending),
    do: age_seconds(pending) < @in_flight_seconds

  def in_flight?(_pending), do: false

  @doc false
  # Under the invoice lock, after a refund went on the ledger: the unresolved one is
  # settled when the ledger has grown by it since it was sent - by rows that name its
  # payment, or name none (recorded by hand under the same provider).
  def settle_booked(%Invoice{} = locked) do
    with %{} = pending <- Invoice.refund_pending(locked),
         %Transaction{} = payment <- repo().get(Transaction, pending["payment_uuid"]),
         true <- booked_since?(pending, payment, refund_rows(locked.uuid)) do
      drop_pending(locked)
    end

    :ok
  end

  defp booked_since?(pending, payment, refunds) do
    named =
      payment
      |> recorded_against(refunds)
      |> Decimal.sub(Decimal.new(pending["recorded_before"]))

    unnamed =
      payment.payment_method
      |> unnamed_total(refunds)
      |> Decimal.sub(Decimal.new(pending["unnamed_before"]))

    Decimal.compare(Decimal.add(named, unnamed), Decimal.new(pending["amount"])) != :lt
  end

  defp unnamed_total(method, refunds) do
    refunds
    |> Enum.filter(fn refund ->
      data = refund.provider_data || %{}
      refund.payment_method == method and not reversed?(data) and names_no_payment?(data)
    end)
    |> Enum.reduce(Decimal.new(0), fn refund, sum ->
      Decimal.add(sum, Decimal.abs(refund.amount))
    end)
  end

  # Written and committed before the provider is asked. A request that found no mark
  # writes one; a repeat goes on only while the mark is still the one it repeats.
  defp mark_pending(invoice, payment, amount, key, resent) do
    with_locked(invoice.uuid, fn locked ->
      case {Invoice.refund_pending(locked), resent} do
        {nil, nil} ->
          refunds = refund_rows(locked.uuid)

          put_pending(locked, %{
            "key" => key,
            "provider" => payment.payment_method,
            "payment_uuid" => payment.uuid,
            "amount" => Decimal.to_string(amount, :normal),
            "currency" => locked.currency,
            "recorded_before" => payment |> recorded_against(refunds) |> Decimal.to_string(),
            "unnamed_before" =>
              payment.payment_method |> unnamed_total(refunds) |> Decimal.to_string(),
            "state" => "sending",
            "at" => DateTime.to_iso8601(DateTime.utc_now())
          })

          {:ok, key, :new}

        {%{"key" => ^resent}, resent} when is_binary(resent) ->
          {:ok, resent, :resent}

        _unresolved ->
          {:error, :refund_unresolved}
      end
    end)
  end

  defp note_pending(invoice, key, state) do
    with_locked(invoice.uuid, fn locked ->
      case Invoice.refund_pending(locked) do
        %{"key" => ^key} = pending -> put_pending(locked, Map.put(pending, "state", state))
        _ -> locked
      end
    end)
  end

  defp clear_pending(invoice, key) do
    with_locked(invoice.uuid, fn locked ->
      case Invoice.refund_pending(locked) do
        %{"key" => ^key} -> drop_pending(locked)
        _ -> locked
      end
    end)
  end

  defp put_pending(locked, pending),
    do: put_metadata(locked, Map.put(locked.metadata || %{}, "refund_pending", pending))

  defp drop_pending(locked),
    do: put_metadata(locked, Map.delete(locked.metadata || %{}, "refund_pending"))

  defp put_metadata(locked, metadata),
    do: locked |> Ecto.Changeset.change(metadata: metadata) |> repo().update!()

  defp with_locked(uuid, fun) do
    {:ok, result} =
      repo().transaction(fn ->
        LockWait.limit(repo())

        case repo().one(from(i in Invoice, where: i.uuid == ^uuid, lock: "FOR UPDATE")) do
          nil -> {:error, :invoice_not_found}
          locked -> fun.(locked)
        end
      end)

    result
  end

  defp fetch_refundable_invoice(uuid) do
    case repo().get(Invoice, uuid) do
      nil -> {:error, :invoice_not_found}
      %Invoice{trashed_at: %DateTime{}} -> {:error, :invoice_trashed}
      invoice -> {:ok, invoice}
    end
  end

  @doc """
  What `refund/3` could give back through `provider` (or any provider when nil) on
  `invoice` right now: the sum over its provider payments, capped by `paid_amount`.
  """
  @spec refundable_amount(Invoice.t(), atom() | String.t() | nil) :: Decimal.t()
  def refundable_amount(%Invoice{} = invoice, provider \\ nil) do
    case refundable_payments(invoice, %{provider: provider && to_string(provider)}) do
      {:ok, payments} ->
        payments
        |> Enum.reduce(Decimal.new(0), fn {_payment, refundable}, sum ->
          Decimal.add(sum, refundable)
        end)
        |> Decimal.min(invoice.paid_amount || Decimal.new(0))

      {:error, _} ->
        Decimal.new(0)
    end
  end

  # ===========================================================================
  # Choosing the payments
  # ===========================================================================

  defp normalize_attrs(attrs) do
    get = fn key -> Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) end

    %{
      amount: parse_amount(get.(:amount)),
      description: blank_to_nil(get.(:description)),
      reason: blank_to_nil(get.(:reason)),
      provider: get.(:provider) && to_string(get.(:provider)),
      transaction_uuid: get.(:transaction_uuid),
      idempotency_key: blank_to_nil(get.(:idempotency_key))
    }
  end

  defp parse_amount(nil), do: nil
  defp parse_amount(""), do: nil
  defp parse_amount(%Decimal{} = amount), do: amount
  defp parse_amount(amount) when is_integer(amount), do: Decimal.new(amount)

  defp parse_amount(amount) when is_binary(amount) do
    case Decimal.parse(String.trim(amount)) do
      {decimal, ""} -> decimal
      _ -> :invalid
    end
  end

  defp parse_amount(_amount), do: :invalid

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  # `{:ok, [{payment, refundable}]}`, newest payment first, only those with
  # something left to give back.
  defp refundable_payments(%Invoice{uuid: uuid}, attrs) do
    payments = provider_payments(uuid, attrs)
    refunds = refund_rows(uuid)

    refundable =
      payments
      |> Enum.map(fn payment -> {payment, refundable_on(payment, refunds)} end)
      |> Enum.filter(fn {_payment, amount} -> Decimal.positive?(amount) end)

    cond do
      payments == [] -> {:error, :no_provider_payments}
      refundable == [] -> {:error, :already_refunded}
      true -> {:ok, refundable}
    end
  end

  defp provider_payments(invoice_uuid, attrs) do
    providers = Enum.map(Providers.all_providers(), &Atom.to_string/1)

    providers =
      case Map.get(attrs, :provider) do
        nil -> providers
        provider -> Enum.filter(providers, &(&1 == provider))
      end

    query =
      from(t in Transaction,
        where:
          t.invoice_uuid == ^invoice_uuid and t.amount > 0 and
            t.payment_method in ^providers and not is_nil(t.provider_transaction_id),
        order_by: [desc: t.inserted_at, desc: t.uuid]
      )

    query =
      case Map.get(attrs, :transaction_uuid) do
        nil -> query
        tx_uuid -> where(query, [t], t.uuid == ^tx_uuid)
      end

    repo().all(query)
  end

  defp refund_rows(invoice_uuid) do
    repo().all(
      from(t in Transaction,
        where: t.invoice_uuid == ^invoice_uuid and t.amount < 0,
        select: %{
          amount: t.amount,
          provider_transaction_id: t.provider_transaction_id,
          payment_method: t.payment_method,
          provider_data: t.provider_data
        }
      )
    )
  end

  defp refundable_on(payment, refunds) do
    payment.amount
    |> Decimal.sub(recorded_against(payment, refunds))
    |> Decimal.max(Decimal.new(0))
  end

  @doc false
  # The refunds recorded against `payment`: those of its method that name it. A
  # refund recorded by hand names no payment; it is not counted against each one
  # (that made an invoice with two payments refundable twice over less), but once,
  # through the `paid_amount` cap. A refund the provider failed, put back on the
  # invoice (`reversed_by_uuid`), gave nothing back.
  def recorded_against(payment, refunds) do
    ids = payment_ids(payment)

    refunds
    |> Enum.filter(fn refund ->
      data = refund.provider_data || %{}

      refund.payment_method == payment.payment_method and not reversed?(data) and
        names_payment?(data, ids, payment.uuid)
    end)
    |> Enum.reduce(Decimal.new(0), fn refund, sum ->
      Decimal.add(sum, Decimal.abs(refund.amount))
    end)
  end

  defp reversed?(provider_data), do: is_binary(provider_data["reversed_by_uuid"])

  defp names_payment?(provider_data, ids, payment_uuid) do
    case provider_data["refunded_transaction_uuid"] do
      uuid when is_binary(uuid) ->
        uuid == payment_uuid

      _ ->
        [provider_data["charge_id"], provider_data["payment_intent_id"]]
        |> Enum.reject(&is_nil/1)
        |> Enum.any?(&(&1 in ids))
    end
  end

  # Every id a payment is known by: the one it was recorded under and the charge
  # and payment-intent ids its provider data carries.
  defp payment_ids(%Transaction{} = payment) do
    data = payment.provider_data || %{}

    [payment.provider_transaction_id, data["charge_id"], data["payment_intent_id"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  # ===========================================================================
  # Planning the amounts
  # ===========================================================================

  defp plan(_invoice, _payments, :invalid), do: {:error, :invalid_amount}

  defp plan(invoice, payments, nil) do
    # Nothing paid (refunded by hand already) while a payment still looks
    # refundable: there is nothing to give back, not a refund of nothing.
    case allocate(payments, invoice.paid_amount || Decimal.new(0)) do
      [] -> {:error, :already_refunded}
      plan -> {:ok, plan}
    end
  end

  defp plan(invoice, payments, %Decimal{} = amount) do
    available =
      Enum.reduce(payments, Decimal.new(0), fn {_payment, refundable}, sum ->
        Decimal.add(sum, refundable)
      end)

    cond do
      not Decimal.positive?(amount) -> {:error, :invalid_amount}
      finer_than_currency?(amount, invoice.currency) -> {:error, :invalid_amount}
      Decimal.compare(amount, invoice.paid_amount) == :gt -> {:error, :exceeds_paid_amount}
      Decimal.compare(amount, available) == :gt -> {:error, :exceeds_refundable}
      true -> {:ok, allocate(payments, amount)}
    end
  end

  # An amount the currency cannot carry (5.005 EUR, 10.5 JPY) is refused before any
  # provider call: split across payments, the newest could be refunded in full and
  # the fractional rest refused by the provider, leaving a part refund behind.
  defp finer_than_currency?(amount, currency) do
    MinorUnits.to_minor_units(amount, currency) == {:error, :fractional_amount}
  end

  # Newest payment first, each giving what it can until `total` is reached.
  defp allocate(payments, total) do
    {plan, _left} =
      Enum.reduce(payments, {[], total}, fn {payment, refundable}, {plan, left} ->
        if Decimal.positive?(left) do
          take = Decimal.min(refundable, left)
          {[{payment, take} | plan], Decimal.sub(left, take)}
        else
          {plan, left}
        end
      end)

    Enum.reverse(plan)
  end

  # ===========================================================================
  # Refunding and recording
  # ===========================================================================

  defp execute(invoice, plan, attrs, resent, admin_user) do
    plan
    |> Enum.reduce_while({:ok, []}, fn {payment, amount}, {:ok, done} ->
      case refund_payment(invoice, payment, amount, attrs, resent, admin_user) do
        {:ok, result} ->
          {:cont, {:ok, [result | done]}}

        {:error, reason} when done == [] ->
          {:halt, {:error, reason}}

        {:error, reason} ->
          {:halt, {:error, {:partially_refunded, Enum.reverse(done), reason}}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  defp refund_payment(invoice, payment, amount, attrs, resent, admin_user) do
    refunds = refund_rows(invoice.uuid)
    before = recorded_against(payment, refunds)
    # A refund that failed and was put back takes `before` back where it was: the
    # count of those keeps "refund it again" from replaying the failed refund.
    failed = failed_against(payment, refunds)
    key = idempotency_key(attrs, payment, {before, failed}, amount)

    with {:ok, key, mark} <- mark_pending(invoice, payment, amount, key, resent) do
      opts =
        [
          currency: invoice.currency,
          idempotency_key: key,
          metadata: %{
            "invoice_uuid" => invoice.uuid,
            "invoice_number" => invoice.invoice_number,
            "transaction_uuid" => payment.uuid
          }
        ]
        |> put_opt(:reason, attrs.reason)
        |> put_opt(:note, attrs.description)

      payment.payment_method
      |> Providers.create_refund(payment.provider_transaction_id, amount, opts)
      |> case do
        {:ok, %RefundResult{status: status}}
        when status in ["failed", "canceled", "cancelled", "FAILED", "CANCELLED", "CANCELED"] ->
          clear_pending(invoice, key)
          {:error, :request_failed}

        {:ok, %RefundResult{} = refund} ->
          invoice
          |> record(payment, refund, amount, refunds, attrs, admin_user)
          |> tap(&after_record(&1, invoice, key))

        {:error, {:outcome_unknown, detail}} = unknown ->
          note_pending(invoice, key, "unknown")

          Logger.warning(
            "[Billing] no clear answer to the #{payment.payment_method} refund of #{amount} " <>
              "#{invoice.currency} on invoice #{invoice.invoice_number}: #{brief(detail)}"
          )

          unknown

        {:error, reason} ->
          # A refusal of a repeat says nothing about the request it repeats.
          if mark == :new, do: clear_pending(invoice, key)

          Logger.warning(
            "[Billing] #{payment.payment_method} refused the refund of #{amount} " <>
              "#{invoice.currency} on invoice #{invoice.invoice_number}: #{brief(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp after_record({:ok, _result}, invoice, key), do: clear_pending(invoice, key)

  # The money left: the mark stays until the refund is on the ledger.
  defp after_record({:error, _not_recorded}, invoice, key),
    do: note_pending(invoice, key, "not_recorded")

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp idempotency_key(%{idempotency_key: key}, payment, _before, _amount) when is_binary(key),
    do: "#{key}:#{payment.uuid}"

  defp idempotency_key(_attrs, payment, {before, 0}, amount),
    do: "pkb-refund:#{payment.uuid}:#{Decimal.to_string(before)}:#{Decimal.to_string(amount)}"

  defp idempotency_key(_attrs, payment, {before, failed}, amount),
    do:
      "pkb-refund:#{payment.uuid}:#{Decimal.to_string(before)}:#{Decimal.to_string(amount)}:f#{failed}"

  defp failed_against(payment, refunds) do
    ids = payment_ids(payment)

    Enum.count(refunds, fn refund ->
      data = refund.provider_data || %{}

      refund.payment_method == payment.payment_method and reversed?(data) and
        names_payment?(data, ids, payment.uuid)
    end)
  end

  defp record(invoice, payment, refund, amount, previous_refunds, attrs, admin_user) do
    refunded = refunded_amount(refund, amount)
    # EveryPay returns the original payment reference for each partial refund.
    reference = refund.provider_refund_id || refund.id
    refund_id = unless reference in payment_ids(payment), do: reference
    payment_data = payment.provider_data || %{}
    # Read before the lock: a provider call never runs under the invoice lock.
    provider_total = replayed_refund_total(refund, payment, invoice.currency)

    ledger_attrs = %{
      payment_method: payment.payment_method,
      description: attrs.description || "Refund via #{payment.payment_method}",
      provider_transaction_id: refund_id,
      provider_data: %{
        "refund_id" => refund_id,
        "refund_status" => refund.status,
        "refunded_transaction_uuid" => payment.uuid,
        "charge_id" =>
          refund.metadata["charge_id"] || payment_data["charge_id"] ||
            charge_id_of(payment.provider_transaction_id),
        "payment_intent_id" =>
          refund.metadata["payment_intent_id"] || payment_data["payment_intent_id"] ||
            intent_id_of(payment.provider_transaction_id),
        "source" => "refund_at_provider"
      }
    }

    result =
      Billing.record_provider_refund(
        invoice,
        ledger_attrs,
        fn locked ->
          unbooked_part(locked, payment, refund_id, previous_refunds, refunded, provider_total)
        end,
        admin_user
      )

    case result do
      {:ok, transaction} ->
        {:ok, %{payment: payment, refund: refund, transaction: transaction}}

      {:error, :already_recorded} ->
        {:ok, %{payment: payment, refund: refund, transaction: nil}}

      {:error, reason} ->
        Logger.error(
          "[Billing] #{payment.payment_method} refund #{refund_id} of #{refunded} " <>
            "#{invoice.currency} on invoice #{invoice.invoice_number} was made but NOT " <>
            "recorded: #{brief(reason)}. The provider's refund webhook books it; " <>
            "otherwise record it by hand with this refund id."
        )

        {:error, {:refunded_not_recorded, refund, reason}}
    end
  end

  # Under the invoice lock: nothing when this refund id is booked already, else
  # what the ledger lacks of it.
  #
  # A new refund: what a webhook booked (without the id) since `before` was read
  # overlaps it.
  #
  # A refund the provider answered a retry with (the key was used before, the
  # first answer was lost): it was made before this attempt, so a webhook may have
  # booked it before `before` was read, and the overlap above cannot see that. It
  # is booked up to the payment's running total instead, the rule the refund
  # webhook books by, so whichever of the two lands second adds nothing. A total
  # read before a concurrent refund books too little at worst, and that refund's
  # own webhook books the rest.
  defp unbooked_part(locked, payment, refund_id, previous_refunds, refunded, provider_total) do
    refunds = refund_rows(locked.uuid)

    if Billing.refund_id_recorded?(locked, refund_id) do
      {:error, :already_recorded}
    else
      missing =
        case provider_total do
          {:ok, total} ->
            total
            |> Decimal.sub(booked_on_payment(payment, refunds))
            |> Decimal.min(refunded)

          :unknown ->
            payment
            |> unidentified_webhook_amount(previous_refunds)
            |> Decimal.add(refunded)
            |> Decimal.sub(unidentified_webhook_amount(payment, refunds))
            |> Decimal.min(refunded)
        end

      if Decimal.positive?(missing), do: {:ok, missing}, else: {:error, :already_recorded}
    end
  end

  # For a replayed refund only, the provider's running total of refunds on the
  # payment, in the invoice's currency; else (or unreadable, another currency)
  # `:unknown`. A new refund is not booked by the total: a total that has not
  # caught up with it yet would book nothing for money that left.
  defp replayed_refund_total(
         %RefundResult{metadata: %{"idempotent_replayed" => true}},
         payment,
         currency
       ),
       do: provider_refunded_total(payment, currency)

  defp replayed_refund_total(_refund, _payment, _currency), do: :unknown

  defp provider_refunded_total(%Transaction{provider_transaction_id: id} = payment, currency)
       when is_binary(id) and is_binary(currency) do
    with {:ok, %{amount_refunded_total: total, currency: code}}
         when is_integer(total) and is_binary(code) <-
           Providers.refunded_total(payment.payment_method, id),
         true <- String.upcase(code) == String.upcase(currency),
         {:ok, amount} <- MinorUnits.from_minor_units(total, currency) do
      {:ok, amount}
    else
      _ -> :unknown
    end
  end

  defp provider_refunded_total(_payment, _currency), do: :unknown

  # What the ledger holds against the payment's running total, counted as the
  # refund webhook counts it (`WebhookProcessor`): every refund of its method that
  # names it or names no payment (one recorded by hand), less those put back.
  defp booked_on_payment(payment, refunds) do
    ids = payment_ids(payment)

    refunds
    |> Enum.filter(fn refund ->
      data = refund.provider_data || %{}

      refund.payment_method == payment.payment_method and not reversed?(data) and
        (names_payment?(data, ids, payment.uuid) or names_no_payment?(data))
    end)
    |> Enum.reduce(Decimal.new(0), fn refund, sum ->
      Decimal.add(sum, Decimal.abs(refund.amount))
    end)
  end

  defp names_no_payment?(data) do
    Enum.all?(
      ["refunded_transaction_uuid", "charge_id", "payment_intent_id"],
      &is_nil(data[&1])
    )
  end

  # Only an unidentified webhook row can overlap this refund. A different
  # identified refund recorded during the request represents separate money.
  defp unidentified_webhook_amount(payment, refunds) do
    unidentified =
      Enum.filter(refunds, fn row ->
        is_nil(row.provider_transaction_id) and
          (row.provider_data || %{})["source"] != "refund_at_provider"
      end)

    recorded_against(payment, unidentified)
  end

  defp refunded_amount(%RefundResult{amount: %Decimal{} = amount}, _requested), do: amount
  defp refunded_amount(_refund, requested), do: requested

  defp charge_id_of("pi_" <> _), do: nil
  defp charge_id_of(id), do: id

  defp intent_id_of("pi_" <> _ = id), do: id
  defp intent_id_of(_id), do: nil

  defp repo, do: RepoHelper.repo()
end
