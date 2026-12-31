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
    `receipt`; EveryPay's API takes none): `:idempotency_key` with the payment's uuid
    appended, or by default one made of the payment, the refunds already recorded
    against it and the amount. Two concurrent requests get one refund. Stripe keeps a
    key for 24 hours, and also a refusal under it: a caller without its own key that
    repeats a refused refund gets the refusal again until then.
  - The ledger row is the refund's own id (`provider_transaction_id`), written under
    the invoice lock. A refund id already in the ledger is not booked again, and
    neither is a part the provider's refund webhook booked first (the webhook
    reconciles the charge's running total, so whichever lands second adds nothing).
    A refund Stripe answers a retry with (`Idempotent-Replayed`) was made before the
    retry, perhaps booked by the webhook in between: it is booked up to the charge's
    running total, read back from Stripe.

  ## Has this been refunded already

  The ledger rows answer it (and `metadata["refunds_dismissed"]`, the refunds on no
  row: an admin dealt with them, or a repeat was answered with one the ledger already
  counted). A row keeps the key of the request that made it, the part sent and the
  whole asked for.

  - A caller's own `:idempotency_key` found there sends nothing: the recorded refund
    is returned, or what is left of it (`{:partially_refunded, [], {:remaining, _}}`),
    `:refund_key_reused` for another amount, `:refund_failed_use_new_key` when the
    provider failed it. A key not found says this is a refund of its own.
  - Without a key of the caller's own (or from the admin dialog), an amount equal to
    a recorded refund's row, part or whole request, however old, sends nothing:
    `{:refund_already_recorded, %{amount:, at:, seen:}}`. `confirmed_another: seen`
    says it is one more refund; it holds while nothing newer equals it. A refund
    without an amount (all that is left) is not held.

  ## A refund of unknown outcome

  Before the provider is asked, the invoice is marked with the refund
  (`metadata["refund_pending"]`, `Invoice.refund_pending/1`), committed under the
  lock that checked the rules above, so a lost answer (`{:outcome_unknown, _}`) or a
  process that died leaves a trace. While the mark is there no other refund is made
  on the invoice (`:refund_unresolved`). The same amount (the part sent, or the whole
  asked for) is that refund again: the same payment, description and reason, under
  the key already sent. A caller's own key that is not the one stored is refused.
  A repeat is not sent:

  - at EveryPay, which takes no key; at PayPal after 44 days; at Stripe after 23
    hours unless the charge's running total shows nothing the ledger does not name;
  - for more than is still paid on the invoice (`:exceeds_paid_amount`);
  - after another refund was recorded on the invoice, until `confirmed_repeat:` names
    the refunds seen (`{:refund_repeat_unconfirmed, seen}`).

  The mark goes when the refund is on the ledger (from here, the provider's webhook,
  or recorded by hand under the same provider; that row is stamped with the request,
  so a refund of the same or a larger amount made in the provider's dashboard while
  our request never arrived takes our key with it), when the provider refuses a
  request that was sent once or reports the refund failed, or when an admin checked
  at the provider (`PhoenixKitBilling.confirm_no_refund_made/2`, not within five
  minutes of the last request; for a refund that was made and would not go on the
  ledger, `dismiss_unrecorded_refund/2`). Inside the caller's transaction nothing is
  sent (`:in_transaction`): the mark would roll back with it.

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
  - `{:error, :refund_unresolved}` / `{:error, :in_transaction}` /
    `{:error, {:refund_already_recorded, held}}` / `{:error, {:refund_repeat_unconfirmed, seen}}` /
    `{:error, :refund_key_reused}` / `{:error, :refund_failed_use_new_key}` - see above
  - `{:error, :subscription_busy}` - the invoice is held by a charge; nothing was sent
  - `{:error, {:outcome_unknown, reason}}` - no telling whether the provider made it
  - `{:error, reason}` - the provider refused the first refund; nothing changed
  - `{:error, {:refunded_not_recorded, refund, reason}}` - the provider made the
    refund and the ledger insert failed: the refund webhook books it, or record it
    by hand with the refund's id
  - `{:error, {:partially_refunded, results, reason}}` - an earlier payment was
    refunded (and is in `results`), a later one failed
  - `{:error, {:partially_refunded, results, {:remaining, amount}}}` - a repeat of a
    refund split across payments did (or found) only a part: `amount` is left
  """

  import Ecto.Query

  require Logger

  import PhoenixKitBilling.LogBrief

  alias PhoenixKit.RepoHelper
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, LockWait, Providers, RefundHistory, Transaction}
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
         :ok <- Billing.check_ledger_currency(invoice.currency) do
      # A provider is never asked under the lock: what the rules need of it is read first.
      total = total_to_check(invoice)

      case LockWait.short(fn -> with_locked(uuid, &decide(&1, attrs, total)) end) do
        {:send, send} -> execute(send, attrs, admin_user)
        {:recorded, results} -> {:ok, results}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp outside_transaction,
    do: if(repo().in_transaction?(), do: {:error, :in_transaction}, else: :ok)

  # The provider's running total, for a repeat past the time Stripe keeps a key.
  defp total_to_check(invoice) do
    with %{"provider" => "stripe"} = pending <- Invoice.refund_pending(invoice),
         true <- age_seconds(pending["first_sent_at"]) >= @stripe_key_seconds,
         %Transaction{} = payment <- repo().get(Transaction, pending["payment_uuid"]) do
      provider_refunded_total(payment, invoice.currency)
    else
      _ -> :unknown
    end
  end

  # ===========================================================================
  # Whether to send, under the invoice lock that writes the mark
  # ===========================================================================

  defp decide(%Invoice{trashed_at: %DateTime{}}, _attrs, _total), do: {:error, :invoice_trashed}

  defp decide(locked, attrs, total) do
    case Invoice.refund_pending(locked) do
      nil -> decide_new(locked, attrs)
      pending -> decide_repeat(locked, pending, attrs, total)
    end
  end

  defp decide_new(locked, attrs) do
    records = RefundHistory.records(locked)
    # A dialog's key is not looked up: the request it names is one more press of the
    # button, which the equal refund on the invoice holds back (`held_back/2`).
    found =
      if attrs.key_source == "caller",
        do: RefundHistory.by_key(records, attrs.idempotency_key)

    cond do
      found not in [nil, []] -> answer_recorded(found, attrs)
      since = refunded_since_not_made(locked, records, attrs) -> since
      held = held_back(records, attrs) -> {:error, {:refund_already_recorded, held}}
      true -> first_leg(locked, attrs)
    end
  end

  # A caller's key that was called not made, and a refund recorded since it was
  # sent: that may be the same money given back some other way, so the request
  # needs a word from someone who saw it, as a repeat of an unresolved one does.
  defp refunded_since_not_made(locked, records, %{key_source: "caller"} = attrs) do
    ids = Enum.map(records, & &1.id)

    with seen when is_list(seen) <-
           RefundHistory.seen_when_not_made(locked, attrs.idempotency_key),
         false <- Enum.all?(ids, &(&1 in seen)),
         false <- all_seen?(ids, attrs.confirmed_repeat) do
      {:error, {:refund_repeat_unconfirmed, ids}}
    else
      _ -> nil
    end
  end

  defp refunded_since_not_made(_locked, _records, _attrs), do: nil

  # The request under this key is on the ledger: nothing is sent. A part the
  # provider failed later is owed again; only when all of them failed is the whole
  # request.
  defp answer_recorded([first | _] = found, attrs) do
    standing = Enum.reject(found, & &1.reversed?)
    requested = first.requested || RefundHistory.parts_total(found)
    left = Decimal.sub(requested, RefundHistory.parts_total(standing))

    cond do
      standing == [] ->
        {:error, :refund_failed_use_new_key}

      attrs.amount && not same?(attrs.amount, requested) ->
        {:error, :refund_key_reused}

      Decimal.positive?(left) ->
        {:error, {:partially_refunded, [], {:remaining, left}}}

      true ->
        {:recorded, Enum.map(standing, &recorded_result/1)}
    end
  end

  defp recorded_result(record) do
    %{
      payment: record.payment_uuid && repo().get(Transaction, record.payment_uuid),
      refund: %RefundResult{
        id: record.refund_id,
        provider_refund_id: record.refund_id,
        status: record.status || "succeeded",
        amount: record.amount
      },
      transaction: nil
    }
  end

  # An equal refund on the invoice, for a request that does not say (by a key of the
  # caller's own, or a confirmation of what is shown) that it is another one.
  defp held_back(records, %{amount: %Decimal{} = amount} = attrs) do
    with false <- attrs.key_source == "caller",
         [_ | _] = equal <- RefundHistory.equal_to(records, amount),
         false <- all_seen?(Enum.map(equal, & &1.id), attrs.confirmed_another) do
      newest =
        equal |> Enum.map(& &1.at) |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

      %{amount: Decimal.round(amount, 2), at: newest, seen: Enum.map(equal, & &1.id)}
    else
      _ -> nil
    end
  end

  defp held_back(_records, _attrs), do: nil

  defp all_seen?(ids, seen), do: is_list(seen) and Enum.all?(ids, &(&1 in seen))

  defp first_leg(locked, attrs) do
    with {:ok, payments} <- refundable_payments(locked, attrs),
         {:ok, [{payment, amount} | rest]} <- plan(locked, payments, attrs.amount) do
      requested =
        attrs.amount ||
          Enum.reduce(rest, amount, fn {_payment, more}, sum -> Decimal.add(sum, more) end)

      request = %{
        requested: requested,
        done_before: Decimal.new(0),
        description: attrs.description,
        reason: attrs.reason
      }

      key = put_mark(locked, payment, amount, attrs, request)

      {:send,
       %{
         invoice: locked,
         leg: {payment, amount},
         rest: rest,
         key: key,
         request: request,
         left: nil
       }}
    end
  end

  # The unresolved refund, when this request asks for it again. The payment and the
  # amount are the ones sent: planning afresh could split them otherwise.
  defp decide_repeat(locked, pending, attrs, total) do
    part = Decimal.new(pending["amount"])
    requested = Decimal.new(pending["requested"])

    with true <- pending["provider"] in @resend_safe,
         true <- attrs.provider in [nil, pending["provider"]],
         true <- attrs.transaction_uuid in [nil, pending["payment_uuid"]],
         true <- attrs.key_source != "caller" or attrs.idempotency_key == pending["request_key"],
         %Transaction{} = payment <- repo().get(Transaction, pending["payment_uuid"]),
         true <- repeats?(locked, attrs, payment, part, requested),
         :ok <- still_paid(locked, part),
         :ok <- repeat_confirmed(locked, pending, attrs),
         :ok <- key_still_held(locked, pending, payment, total) do
      put_pending(
        locked,
        Map.merge(pending, %{"state" => "sending", "last_sent_at" => now_iso()})
      )

      done_before = Decimal.new(pending["done_before"])

      # The whole was asked for, and this part is not all of it.
      left = Decimal.sub(requested, Decimal.add(done_before, part))
      whole? = is_nil(attrs.amount) or same?(attrs.amount, requested)

      {:send,
       %{
         invoice: locked,
         leg: {payment, part},
         rest: [],
         key: pending["key"],
         request: %{
           requested: requested,
           done_before: done_before,
           description: pending["description"],
           reason: pending["reason"]
         },
         left: if(whole? and Decimal.positive?(left), do: left)
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :refund_unresolved}
    end
  end

  defp repeats?(locked, %{amount: nil} = attrs, payment, part, _requested) do
    with {:ok, payments} <- refundable_payments(locked, attrs),
         {:ok, [{%{uuid: uuid}, take} | _]} <- plan(locked, payments, nil) do
      uuid == payment.uuid and Decimal.equal?(take, part)
    else
      _ -> false
    end
  end

  defp repeats?(_locked, %{amount: asked}, _payment, part, requested),
    do: same?(asked, part) or same?(asked, requested)

  defp same?(%Decimal{} = a, %Decimal{} = b), do: Decimal.equal?(a, b)
  defp same?(_a, _b), do: false

  # Before every request: no more than is still paid, and not on a void invoice.
  defp still_paid(locked, amount) do
    if locked.status != "void" and
         Decimal.compare(amount, locked.paid_amount || Decimal.new(0)) != :gt,
       do: :ok,
       else: {:error, :exceeds_paid_amount}
  end

  # Another refund recorded since the request was first sent may be the money back
  # some other way: the repeat needs a word from someone who saw it.
  defp repeat_confirmed(locked, pending, attrs) do
    now = Enum.map(RefundHistory.rows(locked.uuid), & &1.uuid)

    if Enum.all?(now, &(&1 in pending["rows_before"])) or all_seen?(now, attrs.confirmed_repeat),
      do: :ok,
      else: {:error, {:refund_repeat_unconfirmed, now}}
  end

  # Past the time Stripe keeps a key, the same key makes a new refund: only when the
  # charge holds nothing the ledger does not name. One recorded by hand names no
  # payment and may be another refund, so it does not count here.
  defp key_still_held(locked, %{"provider" => "stripe"} = pending, payment, total) do
    cond do
      age_seconds(pending["first_sent_at"]) < @stripe_key_seconds ->
        :ok

      match?({:ok, _}, total) ->
        {:ok, refunded} = total
        named = recorded_against(payment, RefundHistory.rows(locked.uuid))
        if Decimal.compare(refunded, named) == :gt, do: :made, else: :ok

      true ->
        :unknown
    end
  end

  # PayPal has no running total to check against.
  defp key_still_held(_locked, %{"provider" => "paypal"} = pending, _payment, _total) do
    if age_seconds(pending["first_sent_at"]) < @paypal_key_seconds, do: :ok, else: :expired
  end

  defp key_still_held(_locked, _pending, _payment, _total), do: :ok

  # An unreadable time is taken for a very old one.
  defp age_seconds(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> DateTime.diff(DateTime.utc_now(), time)
      _ -> @paypal_key_seconds
    end
  end

  defp age_seconds(_at), do: @paypal_key_seconds

  # ===========================================================================
  # The mark of an unresolved refund
  # ===========================================================================

  @doc false
  # See `PhoenixKitBilling.confirm_no_refund_made/2`: not for a request that may
  # still be running, nor for a refund the provider is known to have made. Where the
  # provider can be asked, it is; no answer is no objection.
  def confirm_not_made(%Invoice{uuid: uuid}, key) do
    seen = uuid |> stored() |> pending_of()
    found? = askable?(seen, key) and made_at_provider?(stored(uuid), seen)

    with_locked(uuid, fn locked ->
      case Invoice.refund_pending(locked) do
        nil ->
          {:ok, locked, nil}

        %{"key" => ^key} = pending ->
          cond do
            not askable?(pending, key) or pending["last_sent_at"] != seen["last_sent_at"] ->
              {:error, :refund_unresolved}

            found? ->
              put_pending(locked, Map.put(pending, "state", "not_recorded"))
              {:error, :refund_found_at_provider}

            true ->
              {:ok, locked |> keep_not_made(pending) |> drop_pending(), pending}
          end

        _another ->
          {:error, :refund_unresolved}
      end
    end)
  end

  # A job repeats its request under its own key, whatever an admin says in the
  # meantime: the key stays, to be compared when it comes back.
  defp keep_not_made(locked, %{"key_source" => "caller"} = pending) do
    entries = RefundHistory.with_not_made(locked, pending)
    put_metadata(locked, Map.put(locked.metadata, "refunds_dismissed", entries))
  end

  defp keep_not_made(locked, _pending), do: locked

  defp stored(uuid), do: repo().get(Invoice, uuid)
  defp pending_of(nil), do: nil
  defp pending_of(invoice), do: Invoice.refund_pending(invoice)

  defp askable?(%{"key" => key} = pending, key),
    do: pending["state"] != "not_recorded" and not in_flight?(pending)

  defp askable?(_pending, _key), do: false

  # Whether the provider shows a refund the ledger lacks: by its running total where
  # it gives one (Stripe, EveryPay), else by looking for the refund itself.
  defp made_at_provider?(invoice, pending) do
    case repo().get(Transaction, pending["payment_uuid"]) do
      nil ->
        false

      payment ->
        case provider_refunded_total(payment, invoice.currency) do
          {:ok, total} ->
            unbooked_ours?(payment, total, pending, RefundHistory.rows(invoice.uuid))

          :unknown ->
            Providers.refund_made?(
              pending["provider"],
              payment.provider_transaction_id,
              pending["key"]
            ) == {:ok, true}
        end
    end
  end

  # The provider's total differs from what the ledger holds, and is enough beyond the
  # rows that name the payment to be ours. A record by hand names none and may be a
  # refund the provider never had, so only the first test counts it - and it may put
  # the ledger above the provider, hiding ours.
  defp unbooked_ours?(payment, total, pending, refunds) do
    beyond_named = Decimal.sub(total, recorded_against(payment, refunds))

    Decimal.compare(total, booked_on_payment(payment, refunds)) != :eq and
      Decimal.compare(beyond_named, Decimal.new(pending["amount"])) != :lt
  end

  @doc false
  # See `PhoenixKitBilling.dismiss_unrecorded_refund/2`. What it was stays on the
  # invoice: it is a refund made, for the rules above.
  def dismiss_unrecorded(%Invoice{uuid: uuid}, key) do
    with_locked(uuid, fn locked ->
      case Invoice.refund_pending(locked) do
        nil ->
          {:ok, locked, nil}

        %{"key" => ^key, "state" => "not_recorded"} = pending ->
          dismissed = RefundHistory.entries(locked) ++ [RefundHistory.dismissed_entry(pending)]

          updated =
            put_metadata(
              locked,
              locked.metadata
              |> Map.delete("refund_pending")
              |> Map.put("refunds_dismissed", dismissed)
            )

          {:ok, updated, pending}

        _another ->
          {:error, :refund_unresolved}
      end
    end)
  end

  @doc false
  # Whether the last request may still be running: an admin is not asked yet.
  def in_flight?(%{"state" => "not_recorded"}), do: false
  def in_flight?(pending), do: age_seconds(pending["last_sent_at"]) < @in_flight_seconds

  @doc false
  # When `in_flight?/1` turns false.
  def in_flight_until(pending) do
    case DateTime.from_iso8601(to_string(pending["last_sent_at"])) do
      {:ok, time, _offset} -> DateTime.add(time, @in_flight_seconds)
      _ -> nil
    end
  end

  @doc false
  # Under the invoice lock, after a refund row went on the ledger: the unresolved one
  # is settled when the ledger has grown by it since it was sent - by rows that name
  # its payment, or name none (recorded by hand under the same provider). The row
  # that settles it keeps the request's key and amounts.
  def settle_booked(%Invoice{} = locked, %Transaction{} = row) do
    with %{} = pending <- Invoice.refund_pending(locked),
         %Transaction{} = payment <- repo().get(Transaction, pending["payment_uuid"]),
         true <- booked_since?(pending, payment, RefundHistory.rows(locked.uuid)) do
      drop_pending(locked)
      stamp(row, pending)
    end

    :ok
  end

  defp stamp(%Transaction{payment_method: provider} = row, %{"provider" => provider} = pending) do
    data = row.provider_data || %{}

    unless data["part_amount"] do
      row
      |> Ecto.Changeset.change(provider_data: Map.merge(data, RefundHistory.stamp(pending)))
      |> repo().update!()
    end
  end

  defp stamp(_row, _pending), do: :ok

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

  # Written and committed, with the invoice locked, before the provider is asked.
  defp put_mark(locked, payment, amount, attrs, request) do
    refunds = RefundHistory.rows(locked.uuid)
    before = recorded_against(payment, refunds)
    # A refund that failed and was put back takes `before` back where it was: the
    # count of those keeps "refund it again" from replaying the failed refund. So
    # does the count of the refunds `before` does not see, or the next refund of
    # the same size would be answered with the old one.
    unseen = unseen_by_total(locked, payment.payment_method, refunds)
    counts = {before, failed_against(payment, refunds), unseen}
    key = idempotency_key(attrs, payment, counts, amount)
    now = now_iso()

    put_pending(locked, %{
      "key" => key,
      "request_key" => attrs.idempotency_key,
      "key_source" => attrs.key_source,
      "provider" => payment.payment_method,
      "payment_uuid" => payment.uuid,
      "amount" => Decimal.to_string(amount, :normal),
      "requested" => Decimal.to_string(request.requested, :normal),
      "done_before" => Decimal.to_string(request.done_before, :normal),
      "description" => request.description,
      "reason" => request.reason,
      "currency" => locked.currency,
      "recorded_before" => Decimal.to_string(before),
      "unnamed_before" => payment.payment_method |> unnamed_total(refunds) |> Decimal.to_string(),
      "rows_before" => Enum.map(refunds, & &1.uuid),
      "state" => "sending",
      "first_sent_at" => now,
      "last_sent_at" => now
    })

    key
  end

  # The mark of a further payment of the same request.
  defp mark_next(invoice, {payment, amount}, attrs, request) do
    with_locked(invoice.uuid, fn locked ->
      with nil <- Invoice.refund_pending(locked),
           :ok <- still_paid(locked, amount) do
        {:ok, put_mark(locked, payment, amount, attrs, request)}
      else
        %{} -> {:error, :refund_unresolved}
        error -> error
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

  # A refusal says nothing about an earlier request of the same refund: the mark goes
  # only when this was the only one.
  defp refused(invoice, key) do
    with_locked(invoice.uuid, fn locked ->
      case Invoice.refund_pending(locked) do
        %{"key" => ^key, "first_sent_at" => at, "last_sent_at" => at} -> drop_pending(locked)
        %{"key" => ^key} = pending -> put_pending(locked, Map.put(pending, "state", "unknown"))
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
      idempotency_key: blank_to_nil(get.(:idempotency_key)),
      key_source: key_source(blank_to_nil(get.(:idempotency_key)), get.(:key_source)),
      confirmed_another: get.(:confirmed_another),
      confirmed_repeat: get.(:confirmed_repeat)
    }
  end

  # Whose key it is: the admin dialog makes a new one each time it is opened.
  defp key_source(nil, _source), do: nil
  defp key_source(_key, source) when source in [:dialog, "dialog"], do: "dialog"
  defp key_source(_key, _source), do: "caller"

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
    refunds = RefundHistory.rows(uuid)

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

  # The first payment is marked already (`decide/3`); each further one is marked as
  # it comes.
  defp execute(send, attrs, admin_user) do
    %{invoice: invoice, leg: leg, key: key, request: request} = send

    case send_leg(invoice, leg, key, request, attrs, admin_user) do
      {:ok, result} ->
        send.rest
        |> Enum.reduce_while(
          {[result], sent(request, leg)},
          &next_leg(&1, &2, send, attrs, admin_user)
        )
        |> case do
          {:error, _reason} = error -> error
          {done, _request} -> finished(Enum.reverse(done), send.left)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp next_leg(leg, {done, request}, %{invoice: invoice}, attrs, admin_user) do
    with {:ok, key} <- mark_next(invoice, leg, attrs, request),
         {:ok, result} <- send_leg(invoice, leg, key, request, attrs, admin_user) do
      {:cont, {[result | done], sent(request, leg)}}
    else
      {:error, reason} ->
        {:halt, {:error, {:partially_refunded, Enum.reverse(done), reason}}}
    end
  end

  defp sent(request, {_payment, amount}),
    do: %{request | done_before: Decimal.add(request.done_before, amount)}

  defp finished(results, nil), do: {:ok, results}
  defp finished(results, left), do: {:error, {:partially_refunded, results, {:remaining, left}}}

  defp send_leg(invoice, {payment, amount}, key, request, attrs, admin_user) do
    refunds = RefundHistory.rows(invoice.uuid)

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
      |> put_opt(:reason, request.reason)
      |> put_opt(:note, request.description)

    payment.payment_method
    |> Providers.create_refund(payment.provider_transaction_id, amount, opts)
    |> case do
      {:ok, %RefundResult{status: status}}
      when status in ["failed", "canceled", "cancelled", "FAILED", "CANCELLED", "CANCELED"] ->
        clear_pending(invoice, key)
        {:error, :request_failed}

      {:ok, %RefundResult{} = refund} ->
        invoice
        |> record(payment, refund, amount, refunds, request, attrs, admin_user)
        |> tap(&after_record(&1, invoice, key))

      {:error, {:outcome_unknown, detail}} = unknown ->
        note_pending(invoice, key, "unknown")

        Logger.warning(
          "[Billing] no clear answer to the #{payment.payment_method} refund of #{amount} " <>
            "#{invoice.currency} on invoice #{invoice.invoice_number}: #{brief(detail)}"
        )

        unknown

      # The provider's word that the request under this key failed: whatever was
      # sent before, nothing of it is on the way.
      {:error, :refund_failed_use_new_key} = failed ->
        clear_pending(invoice, key)
        failed

      {:error, reason} ->
        refused(invoice, key)

        Logger.warning(
          "[Billing] #{payment.payment_method} refused the refund of #{amount} " <>
            "#{invoice.currency} on invoice #{invoice.invoice_number}: #{brief(reason)}"
        )

        {:error, reason}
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

  # With nothing to count the key is the one earlier releases made, so a request
  # they lost is still repeated under it.
  defp idempotency_key(_attrs, payment, {before, failed, unseen}, amount) do
    "pkb-refund:#{payment.uuid}:#{Decimal.to_string(before)}:#{Decimal.to_string(amount)}" <>
      counted("f", failed) <> counted("n", unseen)
  end

  defp counted(_letter, 0), do: ""
  defp counted(letter, count), do: ":#{letter}#{count}"

  # Under this provider: recorded by hand with no payment named, or dealt with by an
  # admin. A record under another method says nothing of what the provider did, and
  # a lost request keeps its key past it.
  defp unseen_by_total(locked, method, refunds) do
    Enum.count(refunds, fn refund ->
      refund.payment_method == method and names_no_payment?(refund.provider_data || %{})
    end) + Enum.count(RefundHistory.dismissed(locked), &(&1["provider"] == method))
  end

  defp failed_against(payment, refunds) do
    ids = payment_ids(payment)

    Enum.count(refunds, fn refund ->
      data = refund.provider_data || %{}

      refund.payment_method == payment.payment_method and reversed?(data) and
        names_payment?(data, ids, payment.uuid)
    end)
  end

  defp record(invoice, payment, refund, amount, previous_refunds, request, attrs, admin_user) do
    refunded = refunded_amount(refund, amount)
    # EveryPay returns the original payment reference for each partial refund.
    reference = refund.provider_refund_id || refund.id
    refund_id = unless reference in payment_ids(payment), do: reference
    # Read before the lock: a provider call never runs under the invoice lock.
    provider_total = replayed_refund_total(refund, payment, invoice.currency)

    ledger_attrs =
      ledger_attrs(
        payment,
        refund,
        refund_id,
        request.description,
        request_of(payment, amount, request, attrs)
      )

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
        # The money left and no row says under which request: it is kept first, and
        # the mark goes only then.
        kept =
          keep_unrowed(invoice, payment, {refund_id, previous_refunds}, amount, request, attrs)

        case kept do
          :ok -> {:ok, %{payment: payment, refund: refund, transaction: nil}}
          {:error, reason} -> {:error, {:refunded_not_recorded, refund, reason}}
        end

      {:error, reason} ->
        not_recorded(invoice, payment, {refund, refund_id, refunded}, reason)
    end
  end

  defp ledger_attrs(payment, refund, refund_id, description, asked) do
    payment_data = payment.provider_data || %{}

    %{
      payment_method: payment.payment_method,
      description: description || "Refund via #{payment.payment_method}",
      provider_transaction_id: refund_id,
      provider_data:
        %{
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
        |> Map.merge(asked)
    }
  end

  defp not_recorded(invoice, payment, {refund, refund_id, refunded}, reason) do
    Logger.error(
      "[Billing] #{payment.payment_method} refund #{refund_id} of #{refunded} " <>
        "#{invoice.currency} on invoice #{invoice.invoice_number} was made but NOT " <>
        "recorded: #{brief(reason)}. The provider's refund webhook books it; " <>
        "otherwise record it by hand with this refund id."
    )

    {:error, {:refunded_not_recorded, refund, reason}}
  end

  # A repeat answered with a refund the ledger already counts gets no row of its
  # own. Without this the next request under its key finds nothing and is sent.
  defp keep_unrowed(invoice, payment, made, amount, request, attrs) do
    keep = fn locked ->
      if not on_record?(locked, attrs.idempotency_key, payment, made, amount) do
        entry = unrowed_entry(locked, payment, elem(made, 0), amount, request, attrs)
        entries = RefundHistory.entries(locked) ++ [entry]
        put_metadata(locked, Map.put(locked.metadata || %{}, "refunds_dismissed", entries))
      end

      :ok
    end

    with_locked(invoice.uuid, keep)
  end

  # A refund a row already names by its id is counted by that row: the entry says
  # nothing of its provider, or the default key would count it a second time.
  defp unrowed_entry(locked, payment, refund_id, amount, request, attrs) do
    counted? = is_binary(refund_id) and Billing.refund_id_recorded?(locked, refund_id)

    RefundHistory.dismissed_entry(%{
      "request_key" => attrs.idempotency_key,
      "key_source" => attrs.key_source,
      "payment_uuid" => payment.uuid,
      "provider" => unless(counted?, do: payment.payment_method),
      "amount" => Decimal.to_string(amount, :normal),
      "requested" => Decimal.to_string(request.requested, :normal)
    })
  end

  # Whether this part of the request is found again: by its key, or, for a request
  # without one, by the refund's id, or by rows for the payment that were not there
  # before it was sent (the webhook's) and hold at least the part. Less than that is
  # another refund booked meanwhile.
  defp on_record?(locked, nil, payment, {refund_id, previous_refunds}, amount) do
    known = MapSet.new(previous_refunds, & &1.uuid)
    ids = payment_ids(payment)

    appeared =
      for row <- RefundHistory.rows(locked.uuid),
          row.uuid not in known,
          names_payment?(row.provider_data || %{}, ids, payment.uuid),
          reduce: Decimal.new(0) do
        total -> Decimal.add(total, Decimal.abs(row.amount))
      end

    (is_binary(refund_id) and Billing.refund_id_recorded?(locked, refund_id)) or
      Decimal.compare(appeared, amount) != :lt
  end

  defp on_record?(locked, key, payment, _made, _amount) do
    locked
    |> RefundHistory.records()
    |> RefundHistory.by_key(key)
    |> Enum.any?(&(&1.payment_uuid == payment.uuid))
  end

  defp request_of(payment, amount, request, attrs) do
    RefundHistory.stamp(%{
      "request_key" => attrs.idempotency_key,
      "key_source" => attrs.key_source,
      "requested" => Decimal.to_string(request.requested, :normal),
      "amount" => Decimal.to_string(amount, :normal),
      "payment_uuid" => payment.uuid
    })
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
    refunds = RefundHistory.rows(locked.uuid)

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
           Providers.refunded_total(payment.payment_method, id, currency),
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

  defp now_iso, do: DateTime.to_iso8601(DateTime.utc_now())

  defp repo, do: RepoHelper.repo()
end
