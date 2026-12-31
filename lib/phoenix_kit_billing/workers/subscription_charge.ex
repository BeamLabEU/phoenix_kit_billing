defmodule PhoenixKitBilling.Workers.SubscriptionCharge do
  @moduledoc """
  Charging a subscription for its period: what signup and the renewal and dunning
  workers share.

  A subscription pays in advance, at the price it stored, so a charge pays for the
  period that starts with it. A period has one invoice, found by the subscription and
  the moment the charge falls due (stored under `metadata["period_end"]`), and that
  invoice is what gets charged. So a retry finds the invoice a decline left open, and
  a period paid some other way (*Mark paid*, or the webhook of a charge whose worker
  crashed) is not charged again.

  A period whose invoice a full refund voided, with no other invoice of it left
  standing, is closed: what was taken was given back, so the subscription moves on with
  no invoice and no charge, and an operator cancels it separately if it is to end. That
  holds for an invoice paid only in part, too. One set to cancel is not moved on. A
  refund that failed at the provider, and a void by hand, leave the period to be charged.

  A card is asked only under the run's own mark. An invoice claimed without one that has
  become chargeable by the second transaction (that refund failed, a flag was lifted) is
  left to the next run, which marks it before the card is asked.

  It takes two transactions:

    1. Under the subscription's row lock, find or create the invoice, and commit. The
       invoice counter is released here, so no other invoice waits on a provider.
    2. Under the subscription's and the invoice's row locks, charge, record and move
       the subscription to its next period.

  What the locks hold off: a second worker, which finds the period moved on, and a
  void or a payment of the invoice, which wait for the charge to be recorded.

  The invoice also records the billing length it was made for
  (`metadata["interval"]`, `["interval_count"]`), and the period moves by that, so a
  plan changed or edited while the invoice is open buys no other length. An invoice
  that does not record one moves by the plan's.

  A subscription with nothing to pay (a free plan) moves to its next period with no
  invoice and no call to a provider, which would refuse the amount.

  ## The price and the tax

  The invoice bills `subscription.price`, in `subscription.currency`: what the plan
  cost when the subscriber took it, not what it costs now.
  `PhoenixKitBilling.change_subscription_type/3` and
  `PhoenixKitBilling.apply_plan_price/1` are what change them.

  That price has the tax inside it, so the card is charged the same with tax on or
  off. The invoice shows the net and the tax at `PhoenixKitBilling.tax_rate_for/1`.

  ## A crash past the charge

  The second transaction rolls back and the invoice survives, so the retry charges
  that invoice again. Two things keep that from reaching the card twice:

    * the provider is told the invoice (`:invoice_uuid`), so the webhook of the first
      charge pays it, and the retry finds it paid. PayPal's events do not carry it;
    * the charge carries an `:idempotency_key` made from the invoice and the attempt:
      a retry of the same attempt repeats the key, and a decline, which commits a new
      attempt, moves it on, or the provider would replay the decline.

  Only Stripe honours the key: PayPal charges in two calls that one key cannot cover,
  and Razorpay and EveryPay have none. So with those, a retry that gets there before
  the webhook can still charge twice, as it always could.

  ## A charge that may have gone through

  For the same reason, a charge on one of those providers that ends without a clear
  answer (a timeout, a provider error, a state that is not final) is not retried by
  anything automatic: the invoice gets `metadata["payment_uncertain"]`
  (`PhoenixKitBilling.Invoice.payment_uncertain/1`), the admins are alerted, and the
  declined callback is handed `{:payment_uncertain, reason}`, on which the workers
  leave the subscription past due with no dunning. Nothing charges that invoice, and
  its pay page offers no payment, until an admin checked the provider and cleared
  the flag (`PhoenixKitBilling.clear_payment_uncertain/1`). A refusal (`refusal?/1`)
  moved no money and goes to dunning as before. A provider module that knows no money
  moved says so too: `{:not_charged, reason}` when the payment call itself was refused
  (a refusal, so a first charge ends the subscription as with any other provider), and
  `{:charge_not_attempted, reason}` when the charge never reached the card, which is
  neither a refusal nor uncertain and goes to dunning as usual. Stripe keeps a key, so
  it has its own way, below.

  ## A process that dies mid-charge

  A deploy, a restart or an out-of-memory kill between the provider taking the money
  and the commit leaves no trace, and the next run would charge again. So the invoice
  is marked (`metadata["payment_uncertain"]`, reason `:charge_started`) and the mark
  committed before the provider is asked. The charge's transaction takes it off, so it
  goes with any committed outcome and stays when that transaction never commits. A run
  that finds it waits (`{:ok, :charge_in_progress}`, on which the workers snooze) and,
  once it is older than a live charge could be, has Stripe asked again (below), or
  leaves the subscription past due for an admin as a charge that may have gone through.

  ## A Stripe charge with no clear answer

  A lost connection, a server error, a key still in use and a payment still processing
  do not say whether the money moved. Stripe
  answers the same request under the same key with the same payment for 24 hours, so
  its mark holds the request (`"request"`: key, amount, currency, card, description and
  the time of the first send - for a first attempt, of the invoice, as the release
  before this one may have used that key), and it is repeated as it was, every hour, for
  23 hours from that first time (`{:ok, :charge_unanswered}`, the subscription past due). No
  attempt is counted, neither the attempts cap nor the grace period ends the
  subscription meanwhile, and nobody is alerted. Only an answer about
  the payment settles a repeat: a success, a decline, a card that needs its holder. Any
  other error leaves the request to be repeated.

  A key Stripe already holds for a request with other parameters is not one of those:
  what was sent under it before cannot be had again by repeating, and after Stripe
  forgets the key a repeat would be a new payment. That charge goes to an admin at
  once, as one that may have gone through.

  It goes to an admin instead, as a charge that may have gone through, once the 23
  hours are over, or when the request no longer fits: another card or none, the invoice
  asking another amount, the subscription cancelled, paused or set to cancel. After the
  admin found no payment, the next charge has a key of its own. A first send dated more
  than five minutes ahead of the clock cannot be trusted, and goes to an admin too.

  ## Set to cancel at the period end

  A charge pays for the period that starts at `current_period_end` (at signup, for the
  first one). With `cancel_at_period_end` the customer declined it, so nothing is sent
  or charged, whether or not that date has come: no repeat, no dunning, no charge after
  an admin found no payment. A request with no answer goes to an admin, dunning waits,
  looking again every day, and the daily run ends the subscription on its date. Only the
  first send at signup (`first_charge/1`) does not look at the flag.

  ## An open checkout

  The invoice's open hosted checkout takes money too, so it is closed before a charge
  (`PhoenixKitBilling.CheckoutClosing`), outside the two transactions. When the
  provider cannot say whether it closed, nothing is charged this time and the result
  is `{:ok, :checkout_open}`, for up to three days past the session's expiry; then the
  invoice is flagged for an admin (reason `:checkout_unanswered`). When the
  customer has paid through it already, the invoice is flagged
  `metadata["payment_uncertain"]` (reason `:checkout_completed`, on Stripe too) and
  waits for the webhook or an admin, like a charge that may have gone through.

  ## A charge in another currency

  A provider that reports a currency other than the invoice's (EveryPay charges in
  its account's currency) is not booked: the charge is kept on the invoice's
  `metadata["unbooked_payments"]` for an admin, who is alerted, and the result is
  `{:error, {:charged_not_recorded, :currency_mismatch}}`.

  ## A charge that could not be recorded

  When the provider took the money and the ledger write was refused or raised, the
  charge is kept the same way, with the reason `"not_recorded"`, and the result is
  `{:error, {:charged_not_recorded, reason}}`. Nothing raises past that point: a failed
  job is retried, and the retry would charge again. The provider's webhook booking the
  charge closes the entry; so does an admin, which queues the retry.
  """

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitBilling, as: Billing

  alias PhoenixKitBilling.{
    BillingProfile,
    CheckoutClosing,
    Invoice,
    Notifications,
    PaymentMethod,
    Providers,
    Subscription,
    SubscriptionType
  }

  alias PhoenixKitBilling.Events
  alias PhoenixKitBilling.Workers.SubscriptionDunningWorker

  require Logger

  import PhoenixKitBilling.LogBrief

  # Longer than any period sold, and short enough that a date can take it.
  @max_interval_count SubscriptionType.max_interval_count()
  @default_grace_days 3
  # A century.
  @max_grace_days 36_500
  # The charge taken in the current transaction, kept outside it for the case it fails.
  @charged {__MODULE__, :charged}
  # How many sessions opened one after another a charge closes before it gives up.
  @checkout_rounds 3

  # The reason of the mark made before the provider is asked (`inspect/1` of the atom
  # `put_payment_uncertain/3` is given).
  #
  # Three limits, each above the one before:
  #
  #   * the longest charge, about 150 s: PayPal's three requests, at most about 50 s
  #     each (5 s for a pooled connection, 30 s to connect, 15 s for the answer, and a
  #     POST is not repeated). Razorpay makes two, Stripe one, EveryPay one of 65 s;
  #   * the charge's transaction, 180 s. The provider is asked inside it, and the
  #     database's own 15 s would drop the connection under a slow answer: the money
  #     taken, nothing committed. The charging jobs set no timeout of their own;
  #   * the age at which another run gives the mark up, 600 s.
  #
  # The requests' limits are on each wait, not on a request as a whole, so an answer
  # that trickles in can outlast them.
  @charge_timeout_ms 180_000
  @started ":charge_started"
  # What `@started` becomes once nobody can still be on the charge.
  @interrupted ":charge_interrupted"
  # Stripe holds the charge's key for another request: with an admin from the start.
  @key_reused ":idempotency_key_reused"
  # A Stripe charge with no clear answer, to be asked again (see the moduledoc).
  @unanswered ":charge_unanswered"
  @abandoned_after_seconds 600
  # Stripe keeps an idempotency key for at least 24 hours, so a request is repeated
  # within 23 of the first time it was sent, every hour.
  @resend_window_seconds 23 * 3600
  @resend_after_seconds 3600
  # How far ahead of the clock a first send may be dated: the clocks of two servers.
  @clock_skew_seconds 300
  # The answers to a repeated request that settle it. Any other error says nothing about
  # the first time: Stripe saves nothing under the key when it rejects a request before
  # running it (a bad key, a rate limit).
  @settling [:card_declined, :payment_method_expired, :requires_action]

  # The subscription before and after what the current transaction wrote, kept until it
  # is committed: only then is the change announced (`Events`).
  @changed {__MODULE__, :changed}

  @typedoc """
  `:description` is sent to the provider and put on the ledger row. `:due?` is asked
  on the locked subscription, before each transaction: `false` leaves everything
  alone. `:declined` runs under the lock when the invoice could not be made or the
  card was refused, and its return value is returned. `:signup` is `true` for the first
  payment of a subscription: `:subscription_created` announces that one, not
  `:subscription_renewed`.
  """
  @type opts :: [
          description: String.t(),
          due?: (Subscription.t() -> boolean()),
          declined: (Subscription.t(), term() -> term()),
          signup: boolean()
        ]

  @doc """
  Charges the subscription for its current period.

  Returns `{:ok, subscription}` for a paid period, `{:ok, :skipped}` when it is not
  due or the invoice became chargeable with no mark made for this run (nothing is
  asked of the card; the next run charges), `{:ok, :payment_uncertain}` or `{:ok, :payment_under_review}` when the invoice
  waits for an admin (nothing is charged and nothing changes), `{:ok,
  :charge_in_progress}` when another run is on this charge (ask again later),
  `{:ok, :checkout_open}` when the invoice's open checkout session could not be
  closed (nothing is charged; ask again later), `{:ok, :charge_unanswered}` when
  Stripe gave no clear answer (a retry is queued), what
  `:declined` returns, or `{:error, {:charged_not_recorded, reason}}` when
  the money was taken and the ledger refused it. **That last one must not be retried:**
  an operator has to reconcile it, and has been told to.

  `{:error, :in_transaction}` inside the caller's own transaction: the period's
  invoice and the mark of a charge under way have to be committed before the provider
  is asked, or a rollback would lose both and the period would be charged again.
  """
  @spec run(Subscription.t(), opts()) :: term()
  def run(%Subscription{} = subscription, opts) do
    due? = Keyword.fetch!(opts, :due?)
    declined = Keyword.fetch!(opts, :declined)

    if RepoHelper.repo().in_transaction?(),
      do: {:error, :in_transaction},
      else: claim_and_charge(subscription, due?, declined, opts)
  end

  defp claim_and_charge(subscription, due?, declined, opts) do
    result =
      under_lock(subscription, fn locked ->
        if due?.(locked),
          do: locked |> period_invoice() |> claim(locked, opts[:description]),
          else: :skipped
      end)

    case result do
      {:ok, %Invoice{} = invoice, mark} ->
        charge_closing_checkout(subscription, invoice, mark, opts, @checkout_rounds)

      {:interrupted, invoice} ->
        report_interrupted(invoice)

      :charge_in_progress ->
        {:ok, :charge_in_progress}

      {:ok, %Subscription{}} = nothing_to_pay ->
        nothing_to_pay

      {:error, reason} ->
        under_lock(subscription, &declined.(&1, reason))

      :skipped ->
        {:ok, :skipped}
    end
  end

  # An open checkout session would take the money a second time, so it is closed
  # first, between the two transactions and outside any lock. A session recorded in
  # between sends the charge round again.
  defp charge_closing_checkout(_subscription, invoice, mark, _opts, 0),
    do: put_off(invoice, mark)

  defp charge_closing_checkout(subscription, invoice, mark, opts, rounds) do
    case close_checkout(subscription, invoice, mark, opts) do
      {:ok, handled} ->
        case settle(subscription, invoice, mark, handled, opts) do
          :checkout_reopened ->
            charge_closing_checkout(subscription, invoice, mark, opts, rounds - 1)

          outcome ->
            outcome
        end

      {:completed, records} ->
        left_to_admin(subscription, invoice, mark, &CheckoutClosing.flag_completed(&1, records))

      {:unanswered, records} ->
        left_to_admin(subscription, invoice, mark, &CheckoutClosing.flag_unanswered(&1, records))

      {:error, :checkout_open} ->
        put_off(invoice, mark)
    end
  end

  # Only where a charge is about to be asked for: a subscriber with no card to charge
  # pays through that very session.
  defp close_checkout(%Subscription{} = subscription, %Invoice{} = invoice, mark, opts) do
    repo = RepoHelper.repo()

    stored =
      Subscription
      |> where([s], s.uuid == ^subscription.uuid)
      |> preload([:subscription_type, :payment_method])
      |> repo.one()

    current = repo.get(Invoice, invoice.uuid)

    if stored && current && opts[:due?].(stored) && charge_follows?(stored, current, mark),
      do: CheckoutClosing.before_charge(current),
      else: {:ok, []}
  end

  # What `pay/4` will find, before the lock.
  defp charge_follows?(%Subscription{} = subscription, %Invoice{} = invoice, mark) do
    unmarked = without_mark(invoice, mark)

    subscription.subscription_type != nil and subscription.payment_method != nil and
      unmarked.status != "paid" and not Invoice.payment_under_review?(unmarked) and
      ensure_chargeable(subscription.payment_method, unmarked) == :ok
  end

  # A session recorded after those closed above were read: any of them, past its
  # expiry too, as a paid one passes its expiry before its webhook arrives.
  defp reopened?(%Subscription{} = locked, %Invoice{} = invoice, mark, handled) do
    Enum.any?(
      CheckoutClosing.unclosed(invoice.metadata),
      &(&1["provider_session_id"] not in handled)
    ) and charge_follows?(locked, invoice, mark)
  end

  # Nothing is charged this time: a session may still be paid, or have been. The next
  # run asks again, for up to three days past its expiry, and then leaves it to an
  # admin (`CheckoutClosing.before_charge/1`).
  defp put_off(%Invoice{} = invoice, %{resend?: true} = mark) do
    _ = release(invoice, mark)
    queue_resend(invoice, @resend_after_seconds)
    {:ok, :charge_unanswered}
  end

  defp put_off(%Invoice{} = invoice, mark) do
    _ = if mark, do: release(invoice, mark)
    {:ok, :checkout_open}
  end

  # A session the customer paid through, or one nobody could ask about in time: the
  # money is taken to be in. Flagged (`flag`), so nothing charges or ends the
  # subscription until the webhook books it, or an admin finds at the provider that
  # there is none. Past due, like a charge interrupted: the period is not paid yet.
  defp left_to_admin(subscription, invoice, mark, flag) do
    result =
      under_lock(subscription, fn locked ->
        repo = RepoHelper.repo()

        with %Invoice{} = current <- lock_invoice(invoice, repo),
             {:flagged, flagged} <- current |> take_off(mark) |> flag.() do
          if locked.status in ["active", "trialing"] and
               flagged.metadata["period_end"] == period_key(locked) do
            {:ok, _past_due} = write_past_due(locked, locked, ["active", "trialing"])
          end

          {:flagged, flagged}
        end
      end)

    case result do
      {:flagged, flagged} ->
        Logger.warning(
          "Invoice #{flagged.invoice_number} of subscription #{subscription.uuid} may have " <>
            "been paid through a checkout session nothing has reported: not charged."
        )

        _ = Notifications.payment_failed(flagged, :payment_uncertain)
        {:ok, :payment_uncertain}

      # Paid or gone meanwhile.
      _settled ->
        {:ok, :skipped}
    end
  end

  @doc """
  Before dunning ends the subscription (attempt cap, grace period): its period invoice's
  checkout may have been paid with nothing reported yet. `:end` when nothing may have
  been; otherwise the invoice is flagged for an admin and the subscription stays past due.
  """
  @spec ask_before_ending(Subscription.t()) ::
          :end | {:ok, :payment_uncertain} | {:ok, :skipped}
  def ask_before_ending(%Subscription{} = subscription) do
    with %Invoice{} = invoice <- find_period_invoice(subscription),
         true <- Invoice.payable?(invoice) do
      case CheckoutClosing.before_end(invoice) do
        :ok ->
          :end

        {:completed, records} ->
          left_to_admin(subscription, invoice, nil, &CheckoutClosing.flag_completed(&1, records))

        {:unanswered, records} ->
          left_to_admin(subscription, invoice, nil, &CheckoutClosing.flag_unanswered(&1, records))
      end
    else
      _ -> :end
    end
  end

  @doc false
  # The numbers of the comment at `@charge_timeout_ms`, for its test.
  def charge_limits,
    do: %{transaction_ms: @charge_timeout_ms, abandoned_after_s: @abandoned_after_seconds}

  @doc """
  Whether this `metadata["payment_uncertain"]` is the mark of a charge that may still
  be running, or of one Stripe is still to be asked about again: there is nothing for
  an admin to check or clear yet.
  """
  @spec charge_in_progress?(map() | nil) :: boolean()
  def charge_in_progress?(mark), do: running?(mark) or resend_pending?(mark)

  @doc """
  Until when the request of this mark is repeated, for a charge Stripe gave no clear
  answer for. `nil` for any other mark, and while a request is on its way.
  """
  @spec resend_until(map() | nil) :: DateTime.t() | nil
  def resend_until(mark) do
    if resend_pending?(mark) and not running?(mark),
      do: DateTime.add(first_sent_at(mark), @resend_window_seconds)
  end

  defp running?(%{"reason" => @started} = mark), do: not abandoned?(mark)
  defp running?(_none_or_settled), do: false

  # A request written down, not answered for, and young enough to be repeated.
  defp resend_pending?(%{"reason" => reason, "request" => %{}} = mark)
       when reason in [@started, @unanswered] do
    case first_sent_at(mark) do
      nil -> false
      at -> DateTime.diff(UtilsDate.utc_now(), at) < @resend_window_seconds
    end
  end

  defp resend_pending?(_none_or_settled), do: false

  # One dated ahead of the clock would stretch the window past Stripe's key.
  defp first_sent_at(%{"request" => %{"first_sent_at" => at}}) do
    with {:ok, sent, _} <- DateTime.from_iso8601(to_string(at)),
         true <- DateTime.diff(sent, UtilsDate.utc_now()) <= @clock_skew_seconds do
      sent
    else
      _ -> nil
    end
  end

  defp first_sent_at(_mark), do: nil

  @doc """
  Takes up the mark on `invoice`, charging nothing: `:charge_in_progress` while it is
  fresh, `:resend` when Stripe is to be asked again with the same request (`run/2` does
  that for a past-due subscription), `:interrupted` once nothing is going to ask, when
  it becomes a charge that may have gone through (past due, admins told), or `:none`
  when there is no mark to take up (a paid invoice just loses its mark).

  A fresh mark is answered at once. Otherwise the invoice is read under the
  subscription's lock, so a charge still running is waited for.
  """
  @spec take_up_charge(Invoice.t()) :: :charge_in_progress | :resend | :interrupted | :none
  def take_up_charge(%Invoice{subscription_uuid: uuid} = invoice) when is_binary(uuid) do
    # A fresh mark is answered without the lock: the live charge holds it.
    if running?(Invoice.payment_uncertain(invoice)),
      do: :charge_in_progress,
      else: take_up_under_lock(invoice)
  end

  def take_up_charge(%Invoice{}), do: :none

  defp take_up_under_lock(%Invoice{subscription_uuid: uuid} = invoice) do
    case under_lock(%Subscription{uuid: uuid}, &take_up_locked(&1, invoice)) do
      {:interrupted, flagged} ->
        report_interrupted(flagged)
        :interrupted

      :charge_in_progress ->
        :charge_in_progress

      {:resend, _mark} ->
        :resend

      _nothing ->
        :none
    end
  end

  @doc """
  Takes up every mark whose process died, whatever became of the subscription since:
  nothing else looks at a cancelled or paused one. The daily run calls it.
  """
  @spec take_up_abandoned_charges() :: :ok
  def take_up_abandoned_charges do
    from(i in Invoice,
      where: not is_nil(i.subscription_uuid),
      where:
        fragment(
          "?->'payment_uncertain'->>'reason' = ANY(?)",
          i.metadata,
          ^[@started, @unanswered]
        )
    )
    |> RepoHelper.repo().all()
    |> Enum.each(&take_up_or_log/1)
  end

  # One that cannot be taken up leaves the others to be.
  defp take_up_or_log(%Invoice{} = invoice) do
    if take_up_charge(invoice) == :resend, do: resend_later(invoice, 0)
  rescue
    error ->
      Logger.error(
        "Could not take up the charge mark on invoice #{invoice.uuid}: " <>
          inspect(error.__struct__)
      )
  end

  defp take_up_locked(%Subscription{} = locked, %Invoice{} = invoice) do
    case lock_invoice(invoice, RepoHelper.repo()) do
      %Invoice{status: "paid"} = current ->
        _ = drop_charge_mark(current)
        :none

      %Invoice{} = current ->
        take_up_mark(Invoice.payment_uncertain(current), current, locked)

      nil ->
        :none
    end
  end

  # Past due first: dunning is what asks again, and no renewal charges meanwhile.
  defp resend_later(%Invoice{subscription_uuid: uuid} = invoice, delay) do
    _ =
      under_lock(%Subscription{uuid: uuid}, fn locked ->
        past_due_for_resend(locked, invoice)
      end)

    queue_resend(invoice, delay)
  end

  defp past_due_for_resend(%Subscription{status: status} = locked, %Invoice{} = invoice)
       when status in ["active", "trialing"] do
    if invoice.metadata["period_end"] == period_key(locked),
      do:
        {:ok, _} =
          write_past_due(locked, locked, ["active", "trialing"], count_attempt: false)
  end

  defp past_due_for_resend(_locked, _invoice), do: :ok

  # An hourly job would meet the last one inside the worker's own hour of uniqueness,
  # so only a waiting one holds the slot, and is moved.
  defp queue_resend(%Invoice{} = invoice, delay) do
    %{
      subscription_uuid: invoice.subscription_uuid,
      period_end: invoice.metadata["period_end"]
    }
    |> SubscriptionDunningWorker.new(
      schedule_in: delay,
      unique: [
        period: 3600,
        keys: [:subscription_uuid, :period_end],
        states: [:available, :scheduled]
      ],
      replace: [scheduled: [:scheduled_at]]
    )
    |> Oban.insert()
    |> case do
      {:ok, _job} ->
        :ok

      # The daily run queues it again.
      {:error, reason} ->
        Logger.warning(
          "Subscription #{invoice.subscription_uuid} has no retry queued: #{brief(reason)}"
        )
    end
  end

  @doc """
  Before a subscription set to cancel is ended at its period's end: a request with no
  answer about it goes to an admin (nothing is sent again for one set to cancel), and a
  charge still running is waited for. `:end` when nothing is waiting; otherwise what the
  job returns. It queues the repeat only if the cancellation was taken back meanwhile.
  """
  @spec ask_again_before_ending(Subscription.t()) ::
          :end | {:ok, :charge_unanswered} | {:snooze, pos_integer()}
  def ask_again_before_ending(%Subscription{} = subscription) do
    with %Invoice{} = invoice <- find_period_invoice(subscription),
         true <- charge_in_progress?(Invoice.payment_uncertain(invoice)) do
      case take_up_charge(invoice) do
        :resend ->
          resend_later(invoice, 0)
          {:ok, :charge_unanswered}

        :charge_in_progress ->
          {:snooze, 600}

        _settled ->
          :end
      end
    else
      _ -> :end
    end
  end

  defp take_up_mark(%{"reason" => reason} = mark, invoice, locked)
       when reason in [@started, @unanswered] do
    cond do
      running?(mark) -> :charge_in_progress
      repeatable?(mark, invoice, locked) -> {:resend, mark}
      true -> interrupted(invoice, locked)
    end
  end

  defp take_up_mark(_none_or_settled, _invoice, _locked), do: :none

  # The stored request can be sent again: within its window, for a subscription that
  # still wants that period, from the same card, for what the invoice still asks.
  defp repeatable?(%{"request" => request} = mark, %Invoice{} = invoice, locked) do
    resend_pending?(mark) and wants_the_period?(locked) and
      locked.subscription_type != nil and
      invoice.metadata["period_end"] == period_key(locked) and
      Invoice.payable?(invoice) and asks_the_same?(request, invoice, locked)
  end

  defp repeatable?(_without_request, _invoice, _locked), do: false

  defp wants_the_period?(%Subscription{status: status} = subscription),
    do:
      status in ["active", "trialing", "past_due"] and
        not Subscription.cancelling?(subscription)

  defp asks_the_same?(nil, _invoice, _locked), do: true

  defp asks_the_same?(request, %Invoice{} = invoice, %Subscription{payment_method: method}) do
    method != nil and method.uuid == request["payment_method_uuid"] and
      PaymentMethod.usable?(method) and invoice.currency == request["currency"] and
      Decimal.equal?(Invoice.remaining_amount(invoice), Decimal.new(request["amount"]))
  end

  @doc """
  Whether the current period's invoice carries the mark of a charge in progress, of one
  whose process died, or of one Stripe gave no clear answer for: `take_up_charge/1`
  waits on it, has it asked again, or hands it to an admin.
  """
  @spec period_charge_started?(Subscription.t()) :: boolean()
  def period_charge_started?(%Subscription{} = subscription) do
    case find_period_invoice(subscription) do
      %Invoice{} = invoice ->
        match?(
          %{"reason" => reason} when reason in [@started, @unanswered],
          Invoice.payment_uncertain(invoice)
        )

      nil ->
        false
    end
  end

  # In the first transaction, with the subscription locked: whether another run is on
  # this invoice's charge, and the mark for this one.
  defp claim({:ok, %Invoice{} = invoice}, %Subscription{} = locked, description) do
    case lock_invoice(invoice, RepoHelper.repo()) do
      %Invoice{} = current -> claim_locked(current, locked, description)
      nil -> :skipped
    end
  end

  defp claim(nothing_to_charge, _locked, _description), do: nothing_to_charge

  # Paid: the money is booked, and the mark of a charge says nothing any more.
  defp claim_locked(%Invoice{status: "paid"} = invoice, _locked, _description),
    do: {:ok, drop_charge_mark(invoice), nil}

  # Closed by a full refund: nothing to ask of the card.
  defp claim_locked(
         %Invoice{status: "void", metadata: %{"voided_by_refund" => %{}}} = invoice,
         _locked,
         _description
       ),
       do: {:ok, invoice, nil}

  defp claim_locked(%Invoice{} = invoice, %Subscription{} = locked, description) do
    case Invoice.payment_uncertain(invoice) do
      %{"reason" => reason} = mark when reason in [@started, @unanswered] ->
        claim_marked(take_up_mark(mark, invoice, locked), invoice)

      nil ->
        {:ok, invoice, put_mark(invoice, locked, description)}

      _may_have_gone_through ->
        {:ok, invoice, nil}
    end
  end

  # Started again, so that another run waits for this one.
  defp claim_marked({:resend, flag}, invoice) do
    stored = write_mark(invoice, %{flag | "reason" => @started, "at" => now_iso()})
    {:ok, stored, %{id: flag["id"], request: flag["request"], resend?: true}}
  end

  defp claim_marked(waiting_or_interrupted, _invoice), do: waiting_or_interrupted

  defp write_mark(%Invoice{} = invoice, flag) do
    invoice
    |> Ecto.Changeset.change(metadata: Map.put(invoice.metadata, "payment_uncertain", flag))
    |> RepoHelper.repo().update!()
  end

  defp now_iso, do: DateTime.to_iso8601(UtilsDate.utc_now())

  defp drop_charge_mark(%Invoice{} = invoice) do
    case Invoice.payment_uncertain(invoice) do
      %{"reason" => reason}
      when reason in [@started, @unanswered, @interrupted, @key_reused] ->
        drop_mark(invoice)

      _another ->
        invoice
    end
  end

  defp drop_mark(%Invoice{} = invoice) do
    invoice
    |> Ecto.Changeset.change(metadata: Map.delete(invoice.metadata, "payment_uncertain"))
    |> RepoHelper.repo().update!()
  end

  # Only where a charge can follow. At Stripe the mark holds the request, to be sent
  # again as it was; elsewhere a repeat would take the money again.
  defp put_mark(%Invoice{} = invoice, %Subscription{} = locked, description) do
    if markable?(locked) and not payment_held?(invoice) and
         ensure_chargeable(locked.payment_method, invoice) == :ok do
      provider = locked.payment_method.provider
      {:ok, stored} = Billing.put_payment_uncertain(invoice, provider, :charge_started)
      flag = Invoice.payment_uncertain(stored)
      request = if provider == "stripe", do: new_request(invoice, locked, description)
      _ = if request, do: write_mark(stored, Map.put(flag, "request", request))

      %{id: flag["id"], request: request, resend?: false}
    end
  end

  defp markable?(%Subscription{payment_method: %PaymentMethod{}} = sub),
    do: sub.subscription_type != nil

  defp markable?(_no_card), do: false

  # What a charge asks for. Stored with a Stripe mark, so that a repeat is the same
  # request under the same key.
  defp new_request(%Invoice{} = invoice, %Subscription{payment_method: method} = sub, about) do
    key = idempotency_key(invoice, sub)

    %{
      "key" => key,
      "amount" => Decimal.to_string(Invoice.remaining_amount(invoice), :normal),
      "currency" => invoice.currency,
      "payment_method_uuid" => method && method.uuid,
      "description" => about,
      "first_sent_at" => key_in_use_since(invoice, key)
    }
  end

  # The key of a first attempt is the one the release before this one made too, at any
  # time since the invoice was made, and it left no mark. Stripe counts its 24 hours
  # from that send, not from this one.
  defp key_in_use_since(%Invoice{uuid: uuid, inserted_at: %DateTime{} = made}, key) do
    if key == "#{uuid}-0", do: DateTime.to_iso8601(made), else: now_iso()
  end

  defp key_in_use_since(%Invoice{}, _key), do: now_iso()

  defp abandoned?(%{"at" => at}) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, made, _} -> DateTime.diff(UtilsDate.utc_now(), made) >= @abandoned_after_seconds
      _ -> true
    end
  end

  # Nobody will finish it: the provider may have the money. Flagged, so dunning and the
  # pay page leave it alone, and past due, so no renewal charges it. The mark keeps its
  # provider and time: that is where and when an admin has to look, whatever card the
  # subscription has by now.
  defp interrupted(%Invoice{} = invoice, %Subscription{} = locked) do
    Logger.warning(
      "A charge of subscription #{locked.uuid} for invoice #{invoice.invoice_number} " <>
        "was started and never finished. Left for an admin to check the provider."
    )

    metadata = put_in(invoice.metadata, ["payment_uncertain", "reason"], @interrupted)

    flagged =
      invoice
      |> Ecto.Changeset.change(metadata: metadata)
      |> RepoHelper.repo().update!()

    if locked.status in ["active", "trialing"] and
         invoice.metadata["period_end"] == period_key(locked) do
      {:ok, _past_due} = write_past_due(locked, locked, ["active", "trialing"])
    end

    {:interrupted, flagged}
  end

  defp report_interrupted(%Invoice{} = invoice) do
    CheckoutClosing.after_hold(invoice.uuid, %{})
    _ = Notifications.payment_failed(invoice, :payment_uncertain)
    {:ok, :payment_uncertain}
  end

  # In the charge's transaction: the mark comes off with whatever that commits, and is
  # back if it never does.
  defp take_off(%Invoice{} = invoice, mark) do
    if marked?(invoice, mark), do: drop_mark(invoice), else: invoice
  end

  defp marked?(%Invoice{} = invoice, %{id: id}),
    do: match?(%{"id" => ^id}, Invoice.payment_uncertain(invoice))

  defp marked?(%Invoice{}, nil), do: false

  # The invoice as `take_off/2` would leave it, with nothing written.
  defp without_mark(%Invoice{} = invoice, mark) do
    if marked?(invoice, mark),
      do: %{invoice | metadata: Map.delete(invoice.metadata, "payment_uncertain")},
      else: invoice
  end

  # The mark of a request sent and not answered for, put (back) on the invoice.
  defp leave_unanswered(%Invoice{} = invoice, flag),
    do: write_mark(invoice, %{flag | "reason" => @unanswered, "at" => now_iso()})

  # Nothing is charged this time. The mark of a first request goes: nothing was sent.
  # One sent before stays, to be asked about again.
  defp set_aside(%Invoice{} = invoice, %{resend?: true} = mark) do
    case Invoice.payment_uncertain(invoice) do
      %{"id" => id} = flag when id == mark.id -> leave_unanswered(invoice, flag)
      _gone_or_another -> invoice
    end
  end

  defp set_aside(%Invoice{} = invoice, mark), do: take_off(invoice, mark)

  # The money is known to have moved and is kept on the invoice: the mark has no more
  # to say, a repeated request's included.
  defp sent(nil), do: nil
  defp sent(mark), do: %{mark | resend?: false}

  # After the charge's transaction was rolled back and the charge noted on the invoice.
  # Never raises: left on, the mark stops the next charge until an admin looked.
  defp release(%Invoice{} = invoice, mark) do
    repo = RepoHelper.repo()

    repo.transaction(fn ->
      with %Invoice{} = current <- lock_invoice(invoice, repo), do: set_aside(current, mark)
    end)
  catch
    kind, value ->
      Logger.error(
        "Could not take the charge mark off invoice #{invoice.uuid}: " <>
          inspect(failure(kind, value))
      )
  end

  @doc """
  Whether the current period needs no charge: its invoice is paid, or a full refund
  voided it - what was taken was given back, so the period is closed and is not billed
  again. A refund that failed at the provider takes that marker off, and a void by hand
  never had it. A subscription set to cancel is not moved on by a refund: it ends.
  """
  @spec period_paid?(Subscription.t()) :: boolean()
  def period_paid?(%Subscription{} = subscription), do: closing_invoice(subscription) != nil

  @doc """
  Whether dunning can settle the current period without a charge: `period_paid?/1`,
  except where only a refund closed it and there is no plan to move the period by. That
  one is dunned like any other, so the attempts cap and the grace period end it; a
  paid period is not ended over a plan that is gone.
  """
  @spec period_settleable?(Subscription.t()) :: boolean()
  def period_settleable?(%Subscription{} = subscription) do
    case closing_invoice(subscription) do
      nil -> false
      %Invoice{status: "paid"} -> true
      _refunded -> subscription.subscription_type != nil
    end
  end

  # The invoice that closes the current period: a paid one, or, with no invoice of the
  # period left standing, the one a full refund voided.
  defp closing_invoice(%Subscription{} = subscription) do
    case find_period_invoice(subscription) do
      %Invoice{status: "paid"} = paid ->
        paid

      nil ->
        if Subscription.cancelling?(subscription),
          do: nil,
          else: find_refunded_invoice(subscription)

      _open ->
        nil
    end
  end

  @doc """
  Whether a payment held on the current period's invoice waits for an admin
  (`Invoice.payment_under_review?/1`), other than a charge that may have gone
  through: the customer has paid something, and `run/2` charges nothing meanwhile.
  """
  @spec period_payment_held?(Subscription.t()) :: boolean()
  def period_payment_held?(%Subscription{} = subscription) do
    case find_period_invoice(subscription) do
      %Invoice{} = invoice -> payment_held?(invoice)
      nil -> false
    end
  end

  @doc """
  Whether the current period's invoice carries a charge that may have gone through
  (`Invoice.payment_uncertain/1`): `run/2` charges nothing, and dunning neither
  charges nor ends the subscription until an admin checked the provider.
  """
  @spec period_payment_uncertain?(Subscription.t()) :: boolean()
  def period_payment_uncertain?(%Subscription{} = subscription) do
    case find_period_invoice(subscription) do
      %Invoice{} = invoice -> Invoice.payment_uncertain(invoice) != nil
      nil -> false
    end
  end

  defp payment_held?(%Invoice{} = invoice) do
    Invoice.payment_uncertain(invoice) == nil and Invoice.payment_under_review?(invoice)
  end

  @doc """
  Takes the first payment of a subscription just created, which has a period of no
  length until it is paid.

  Declined (a refusal: see `refusal?/1`), the subscription ends here and its invoice
  is voided, and the reason is returned: it never started. A charge that fails without
  a refusal (a timeout, a provider error) leaves it past due with its invoice open and
  dunning queued, and returns `{:error, {:first_charge_retrying, reason}}`. A crash leaves it `active` with that empty period, so
  the daily renewal run takes it from there, on the same invoice.

  Returns `{:ok, subscription}` or `{:error, reason}`. Like `run/2`, that can be
  `{:error, {:charged_not_recorded, reason}}`: the subscription is left past due, with
  no retry, for an operator. And `{:error, :in_transaction}`, with nothing done.
  """
  @spec first_charge(Subscription.t()) :: {:ok, Subscription.t()} | {:error, term()}
  def first_charge(%Subscription{current_period_end: period_end} = subscription) do
    result =
      run(subscription,
        description: "Subscription first payment",
        due?: &first_charge_due?(&1, period_end),
        declined: fn _locked, reason -> {:declined, reason} end,
        signup: true
      )

    case result do
      {:ok, %Subscription{}} = paid ->
        paid

      {:error, :in_transaction} = refused ->
        refused

      # Another run has it: whatever that does stands.
      {:ok, waiting} when waiting in [:skipped, :charge_in_progress] ->
        {:ok, RepoHelper.repo().get!(Subscription, subscription.uuid)}

      {:declined, reason} ->
        if refusal?(reason) do
          {:ok, _ended} = end_subscription(subscription, "First payment declined")
          {:error, reason}
        else
          retry_first_charge(subscription, reason)
        end

      {:error, {:charged_not_recorded, _reason}} = error ->
        case mark_past_due_after_charge(subscription, signup: true) do
          # The provider's webhook booked it meanwhile: paid after all.
          {:ok, %Subscription{status: "active"} = paid} -> {:ok, paid}
          _past_due -> error
        end

      # The charge could not be noted: the money may be gone, and the caller must not
      # offer to try again (the form leaves on this shape).
      {:ok, waiting} when waiting in [:payment_uncertain, :payment_under_review] ->
        {:ok, _past_due} = mark_past_due(subscription, signup: true)
        {:error, {:payment_uncertain, waiting}}

      # The open checkout could not be closed: nothing was asked of the card.
      {:ok, :checkout_open} ->
        retry_first_charge(subscription, :checkout_open)

      # Stripe gave no clear answer: past due already, the retry queued.
      {:ok, :charge_unanswered} ->
        unanswered_first_charge(subscription)
    end
  end

  # Its webhook may have booked the payment by now. No attempt is counted: nothing
  # has failed yet.
  defp unanswered_first_charge(%Subscription{} = subscription) do
    case mark_past_due(subscription, count_attempt: false, signup: true) do
      {:ok, %Subscription{status: "active"} = paid} -> {:ok, paid}
      _past_due -> {:error, {:first_charge_retrying, :charge_unanswered}}
    end
  end

  # Not a refusal (a timeout, a provider outage, a configuration problem): the card may
  # well be good, so the subscription is not ended. It goes past due with the invoice
  # open, and dunning retries it like a failed renewal, attempts and grace included.
  # No immediate retry: only Stripe honours the idempotency key (see the moduledoc).
  # A provider's webhook may book the charge before this: `mark_past_due/2` then starts
  # the next period, and the signup succeeded.
  defp retry_first_charge(%Subscription{} = subscription, reason) do
    case mark_past_due(subscription, signup: true) do
      {:ok, %Subscription{status: "active"} = paid} -> {:ok, paid}
      {:ok, past_due} -> await_first_payment(past_due, reason)
    end
  end

  defp await_first_payment(%Subscription{} = subscription, {:payment_uncertain, _} = reason) do
    Logger.warning(
      "First payment of subscription #{subscription.uuid} may have gone through at the " <>
        "provider: #{brief(reason)}. Left past due for an admin, with no retry."
    )

    {:error, reason}
  end

  defp await_first_payment(%Subscription{} = past_due, reason) do
    Logger.warning(
      "First payment of subscription #{past_due.uuid} failed without a refusal: " <>
        "#{brief(reason)}. Left past due for dunning."
    )

    %{
      subscription_uuid: past_due.uuid,
      period_end: DateTime.to_iso8601(past_due.current_period_end)
    }
    |> SubscriptionDunningWorker.new(schedule_in: 86_400)
    |> Oban.insert()

    {:error, {:first_charge_retrying, reason}}
  end

  @refusals [
    :card_declined,
    :payment_method_expired,
    :requires_action,
    :no_payment_method,
    :payment_method_not_usable,
    :invoice_not_payable,
    :currency_not_supported,
    :no_plan
  ]

  @doc false
  # Whether a failed charge is the provider or the card saying no, as opposed to the
  # charge not getting through. Stripe passes its other card errors on as its own map.
  # `{:not_charged, reason}` is a provider module saying the payment call itself was
  # refused and no money moved: a refusal, so a first charge ends the subscription.
  @spec refusal?(term()) :: boolean()
  def refusal?({:not_charged, _reason}), do: true
  def refusal?(reason) when reason in @refusals, do: true
  def refusal?(%{"type" => "card_error"}), do: true
  def refusal?(_reason), do: false

  # Failures that come before the charge is asked for: no money can have moved.
  @no_request [
    :provider_not_found,
    :provider_not_available,
    :not_configured,
    :authentication_failed,
    :unknown_currency,
    :fractional_amount
  ]

  @doc false
  # Whether a failed charge may still have taken the money: a provider that honours
  # no idempotency key (everything but Stripe), and an answer that is neither a
  # refusal nor a failure before the request. `{:not_charged, reason}` is a provider
  # module saying the payment call was refused; `{:charge_not_attempted, reason}` says
  # the charge never reached the card (the order could not be created). Neither may
  # have taken money.
  @spec uncertain?(String.t() | atom() | nil, term()) :: boolean()
  def uncertain?(_provider, {:not_charged, _reason}), do: false
  def uncertain?(_provider, {:charge_not_attempted, _reason}), do: false

  def uncertain?(provider, reason) do
    to_string(provider) != "stripe" and not refusal?(reason) and reason not in @no_request
  end

  defp first_charge_due?(%Subscription{} = locked, period_end) do
    locked.status == "active" and DateTime.compare(locked.current_period_end, period_end) == :eq
  end

  @doc """
  Ends the subscription now and voids what it still has open: nothing is owed for a
  period that was not given. An invoice with money on it is left for an operator
  (`:invoice_has_payments`).

  Only the subscription as given is ended (`cancel_subscription/2` with
  `if_unchanged`): a job reads it before it asks the provider. One that moved on
  meanwhile is left as it is stored and returned so; if it was cancelled, what it
  has open is still voided.
  """
  @spec end_subscription(Subscription.t(), String.t()) ::
          {:ok, Subscription.t()} | {:error, term()}
  def end_subscription(%Subscription{} = subscription, reason) do
    opts = [immediately: true, if_unchanged: true]

    case Billing.cancel_subscription(subscription, opts) do
      {:ok, cancelled} ->
        void_open_invoices(cancelled, reason)
        {:ok, cancelled}

      {:error, :subscription_changed} ->
        left_as_found(subscription, reason)

      {:error, _reason} = error ->
        error
    end
  end

  defp left_as_found(%Subscription{uuid: uuid}, reason) do
    stored = RepoHelper.repo().get!(Subscription, uuid)

    Logger.info(
      "Subscription #{uuid} is #{stored.status} now, not what this job read: " <>
        "not ended (#{reason})"
    )

    if Subscription.cancelled?(stored), do: void_open_invoices(stored, reason)
    {:ok, stored}
  end

  @doc """
  Moves the subscription to `past_due`, with the grace period starting now, which also
  keeps the daily renewal run from charging it.

  Written only while the stored row is still `active`, `trialing` or `past_due`, in
  the period the given struct shows: a job reads it before it asks the provider. A
  cancelled one is never brought back, or dunning would charge it again. With
  `also_paused: true` a paused one is marked too: for money taken that the ledger
  refused, where a resume would have the period charged a second time.

  It counts a renewal attempt, unless `count_attempt: false`: a charge with no answer
  yet has not failed.

  A period whose invoice is paid meanwhile (the provider's webhook) is not marked: an
  `active`, `trialing` or `past_due` subscription moves to the next period instead,
  and a paused one stays as it is.

  Returns `{:ok, subscription}` as it is now stored, marked, moved or left as found.
  """
  @spec mark_past_due(Subscription.t(), keyword()) :: {:ok, Subscription.t()} | {:error, term()}
  def mark_past_due(%Subscription{} = subscription, opts \\ []) do
    from =
      if opts[:also_paused],
        do: ~w(active trialing past_due paused),
        else: ~w(active trialing past_due)

    case under_lock(subscription, &write_past_due(&1, subscription, from, opts), opts) do
      :skipped -> {:error, :not_found}
      result -> result
    end
  end

  @doc false
  # After money was taken and not recorded: past due, so nothing charges the period
  # again. Never raises, as a failed job is retried and charges again.
  @spec mark_past_due_after_charge(Subscription.t(), keyword()) ::
          {:ok, Subscription.t() | :charged_not_recorded}
  def mark_past_due_after_charge(%Subscription{} = subscription, opts \\ []) do
    case mark_past_due(subscription, [also_paused: true] ++ opts) do
      {:ok, _stored} = marked -> marked
      {:error, reason} -> not_marked(subscription, reason)
    end
  catch
    kind, value -> not_marked(subscription, failure(kind, value))
  end

  defp not_marked(%Subscription{uuid: uuid}, reason) do
    Logger.error(
      "Subscription #{uuid} was charged, the payment is not recorded, and it could not be " <>
        "marked past due: #{brief(reason)}. Check it before the next renewal run."
    )

    {:ok, :charged_not_recorded}
  end

  defp write_past_due(%Subscription{} = stored, %Subscription{} = read, from, opts \\ []) do
    cond do
      stored.status not in from or stored.current_period_end != read.current_period_end ->
        Logger.info(
          "Subscription #{stored.uuid} is #{stored.status} now, not what this job read: " <>
            "not marked past due"
        )

        {:ok, stored}

      # The provider's webhook booked the charge while the job was on its way here.
      # Past due, nothing would start the next period.
      # Without a plan there is no next period to start: past due, as before.
      stored.subscription_type != nil and period_paid?(stored) ->
        keep_paid(stored)

      true ->
        stored
        |> Subscription.past_due_changeset(DateTime.add(UtilsDate.utc_now(), grace_days(), :day))
        |> counting(Keyword.get(opts, :count_attempt, true))
        |> RepoHelper.repo().update()
        |> note_change(stored)
    end
  end

  defp counting(changeset, true), do: changeset
  defp counting(changeset, false), do: Ecto.Changeset.delete_change(changeset, :renewal_attempts)

  # A paused one stays so: the daily run finds the period paid once it is resumed.
  defp keep_paid(%Subscription{status: "paused"} = stored), do: {:ok, stored}

  defp keep_paid(%Subscription{} = stored),
    do: next_period(stored, closing_invoice(stored), RepoHelper.repo())

  # Called after the provider was asked, so it must not raise. Kept between no grace
  # and a century: `DateTime.add/3` cannot take an arbitrary number of days.
  defp grace_days do
    "billing_subscription_grace_days"
    |> Settings.get_integer_setting(@default_grace_days)
    |> max(0)
    |> min(@max_grace_days)
  end

  defp void_open_invoices(%Subscription{uuid: uuid}, reason) do
    from(i in Invoice,
      where:
        i.subscription_uuid == ^uuid and i.status in ["sent", "overdue"] and
          is_nil(i.trashed_at)
    )
    |> RepoHelper.repo().all()
    |> Enum.each(fn invoice ->
      with {:error, refusal} <- Billing.void_invoice(invoice, reason) do
        Logger.warning(
          "Invoice #{invoice.invoice_number} left open on ended subscription #{uuid}: " <>
            brief(refusal)
        )
      end
    end)
  end

  defp under_lock(%Subscription{} = subscription, fun, opts \\ []) do
    repo = RepoHelper.repo()
    # What a transaction that was rolled back left.
    unless repo.in_transaction?(), do: Process.delete(@changed)

    {:ok, result} =
      repo.transaction(fn ->
        case lock_subscription(subscription, repo) do
          nil -> :skipped
          locked -> fun.(locked)
        end
      end)

    announce_change(opts)
    result
  end

  defp note_change({:ok, %Subscription{} = now} = written, %Subscription{} = before) do
    Process.put(@changed, {before, now})
    written
  end

  defp note_change(refused, _before), do: refused

  # After a commit. Inside another transaction nothing is final yet: when that one is
  # the charge's (`:declined` marks the subscription there), `conclude/5` announces the
  # change; when it is the caller's, nobody does.
  defp announce_change(opts) do
    with false <- RepoHelper.repo().in_transaction?(),
         {before, now} <- Process.delete(@changed) do
      before |> before_signup(now, opts[:signup]) |> Events.broadcast_subscription_change(now)
    end
  end

  # `:subscription_created` announces the first period, so only a change of status is
  # left to tell: one already announced as past due is active after all.
  defp before_signup(before, %Subscription{status: "active"} = now, true),
    do: %{before | current_period_end: now.current_period_end}

  defp before_signup(before, _now, _signup), do: before

  defp lock_subscription(%Subscription{uuid: uuid}, repo) do
    from(s in Subscription,
      where: s.uuid == ^uuid,
      lock: "FOR UPDATE",
      preload: [:subscription_type, :payment_method, :billing_profile]
    )
    |> repo.one()
  end

  defp period_invoice(%Subscription{} = subscription) do
    case find_period_invoice(subscription) || find_refunded_invoice(subscription) do
      nil -> bill_period(subscription)
      invoice -> {:ok, invoice}
    end
  end

  @doc """
  The invoice of the subscription's current period (by `metadata["period_end"]`),
  leaving void and trashed ones out, or nil.
  """
  @spec current_period_invoice(Subscription.t()) :: Invoice.t() | nil
  def current_period_invoice(%Subscription{} = subscription),
    do: find_period_invoice(subscription)

  # A void or trashed invoice is no longer the period's: dunning goes on, and makes
  # another.
  defp find_period_invoice(%Subscription{uuid: uuid} = subscription) do
    period_end = period_key(subscription)

    from(i in Invoice,
      where: i.subscription_uuid == ^uuid and i.status != "void" and is_nil(i.trashed_at),
      where: fragment("?->>'period_end' = ?", i.metadata, ^period_end),
      order_by: [desc: i.inserted_at, desc: i.uuid],
      limit: 1
    )
    |> RepoHelper.repo().one()
  end

  # The period's invoice a full refund voided (`metadata["voided_by_refund"]`), or nil.
  defp find_refunded_invoice(%Subscription{uuid: uuid} = subscription) do
    period_end = period_key(subscription)

    from(i in Invoice,
      where: i.subscription_uuid == ^uuid and i.status == "void" and is_nil(i.trashed_at),
      where: fragment("?->>'period_end' = ?", i.metadata, ^period_end),
      where: fragment("?->'voided_by_refund' IS NOT NULL", i.metadata),
      order_by: [desc: i.inserted_at, desc: i.uuid],
      limit: 1
    )
    |> RepoHelper.repo().one()
  end

  defp period_key(%Subscription{current_period_end: period_end}) do
    DateTime.to_iso8601(period_end)
  end

  defp bill_period(%Subscription{subscription_type: nil}), do: {:error, :no_plan}

  defp bill_period(%Subscription{price: price} = subscription) do
    if Decimal.positive?(price),
      do: create_period_invoice(subscription),
      else: next_period(subscription, nil, RepoHelper.repo())
  end

  defp create_period_invoice(%Subscription{billing_profile: profile} = subscription) do
    tax_rate = Billing.tax_rate_for(profile)
    {net, tax} = Invoice.split_included_tax(subscription.price, tax_rate)

    line_items = [
      %{
        "name" => "#{subscription.plan_name} subscription",
        "description" =>
          "#{SubscriptionType.interval_description(subscription.subscription_type)}",
        "quantity" => 1,
        "unit_price" => net,
        "total" => net
      }
    ]

    Billing.create_invoice(subscription.user_uuid, %{
      subscription_uuid: subscription.uuid,
      billing_details: billing_details(profile),
      currency: subscription.currency,
      status: "sent",
      due_date: Date.utc_today(),
      notes: "Subscription: #{subscription.plan_name}",
      line_items: line_items,
      subtotal: net,
      tax_rate: tax_rate,
      tax_amount: tax,
      total: subscription.price,
      # The length the price was billed for: the plan may be changed or edited before
      # the money comes in.
      metadata: %{
        "period_end" => period_key(subscription),
        "interval" => subscription.subscription_type.interval,
        "interval_count" => subscription.subscription_type.interval_count
      }
    })
  end

  defp billing_details(nil), do: %{}
  defp billing_details(%BillingProfile{} = profile), do: BillingProfile.to_snapshot(profile)

  defp settle(%Subscription{} = subscription, %Invoice{} = invoice, mark, handled, opts) do
    repo = RepoHelper.repo()
    Process.delete(@charged)

    result =
      keeping_the_charge(fn ->
        repo.transaction(
          fn -> settle_locked(subscription, invoice, mark, handled, opts, repo) end,
          timeout: @charge_timeout_ms
        )
      end)

    if match?({:ok, _committed}, result), do: announce_change(opts)
    conclude(result, Process.delete(@charged), invoice, mark)
  end

  # Under both locks: everything is read again, a session recorded since the close
  # included.
  defp settle_locked(subscription, invoice, mark, handled, opts, repo) do
    locked = lock_subscription(subscription, repo)
    due = locked && opts[:due?].(locked)
    current = locked && lock_invoice(invoice, repo)

    cond do
      !(due && current) ->
        _ = current && set_aside(current, mark)
        :skipped

      # A card is asked only under this run's own mark. Claimed with none (closed by a
      # refund, under a flag), the invoice has since become chargeable: the refund failed,
      # the flag was lifted. The next run claims it, and marks it before the charge.
      mark == nil and charge_follows?(locked, current, mark) ->
        :skipped

      reopened?(locked, current, mark, handled) ->
        :checkout_reopened

      true ->
        settle_due(locked, current, mark, opts, repo)
    end
  end

  # What the mark says it will ask for is what is asked, or nothing: a first request
  # that no longer fits is left to the next run, a repeated one to `take_up_mark/3`.
  defp settle_due(locked, current, mark, opts, repo) do
    flag = Invoice.payment_uncertain(current)
    unmarked = take_off(current, mark)

    if unmarked.status == "paid" or
         asks_the_same?(mark && mark.request, unmarked, locked) do
      pay(locked, unmarked, %{mark: mark, flag: flag}, opts, repo)
    else
      _ = if mark && mark.resend?, do: leave_unanswered(unmarked, flag)
      :skipped
    end
  end

  # After the commit: a notification reports a committed fact, and in a transaction
  # the ledger aborted its write would be lost. `charge` is what `pay` noted when the
  # provider took the money, or could not be asked whether it did.
  defp conclude(result, charge, invoice, mark) do
    case {result, charge} do
      {{:ok, {:paid, renewed, amount}}, _taken} ->
        _ = Notifications.payment_received(invoice, amount)
        {:ok, renewed}

      # Stripe gave no clear answer: the request stays on the invoice and is repeated.
      {{:ok, {:unanswered, unanswered}}, _taken} ->
        Logger.warning(
          "Stripe gave no clear answer for invoice #{unanswered.invoice_number} " <>
            "(#{unanswered.uuid}): the same request is repeated in an hour."
        )

        # Its webhook may have booked the payment by now: nothing to ask then.
        if RepoHelper.repo().get!(Invoice, unanswered.uuid).status != "paid",
          do: queue_resend(unanswered, @resend_after_seconds)

        {:ok, :charge_unanswered}

      {{:ok, {:uncertain, declined}}, _taken} ->
        _ = Notifications.payment_failed(invoice, :payment_uncertain)
        declined

      # The charge went through in another currency: the ledger write was rolled
      # back, and the charge is kept on the invoice for an admin (outside the
      # transaction, which would have taken it along).
      {{:error, {:currency_mismatch, charge}}, _taken} ->
        if hold_charge(invoice, charge, "currency_mismatch") != :not_held,
          do: release(invoice, sent(mark))

        _ = Notifications.payment_failed(invoice, :currency_mismatch)
        {:error, {:charged_not_recorded, :currency_mismatch}}

      {{:ok, :skipped}, _taken} ->
        {:ok, :skipped}

      {{:ok, other}, _taken} ->
        other

      # The money was taken and nothing was committed.
      {{:error, reason}, %{} = charge} ->
        if not_recorded(invoice, charge, ledger_reason(reason)) != :not_held,
          do: release(invoice, sent(mark))

        {:error, {:charged_not_recorded, ledger_reason(reason)}}

      # The provider may have the money and that could not be noted. Not retried: the
      # mark made before the charge is still on the invoice.
      {{:error, reason}, :in_doubt} ->
        Logger.error(
          "A charge for invoice #{invoice.invoice_number} (#{invoice.uuid}) may have gone " <>
            "through and could not be noted: #{brief(reason)}. Check the provider."
        )

        _ = Notifications.payment_failed(invoice, :payment_uncertain)
        {:ok, :payment_uncertain}
    end
  end

  # A raise after the provider took the money (the database, the ledger) would fail the
  # job, and the retry would charge again. Without a charge it is raised as it was.
  defp keeping_the_charge(fun) do
    fun.()
  catch
    kind, value ->
      if Process.get(@charged) do
        {:error, failure(kind, value)}
      else
        :erlang.raise(kind, value, __STACKTRACE__)
      end
  end

  # The kind of failure only: a message may carry the row's values.
  defp failure(:error, %{__exception__: true, __struct__: name}), do: {:raised, name}
  defp failure(kind, _value), do: {:raised, kind}

  defp ledger_reason({:charged_not_recorded, reason}), do: reason
  defp ledger_reason(reason), do: reason

  defp not_recorded(%Invoice{} = invoice, charge, reason) do
    Logger.error(
      "Charged #{charge.amount} #{code(charge.currency || invoice.currency)} for invoice " <>
        "#{invoice.invoice_number} " <>
        "(#{invoice.uuid}) but failed to record it: #{brief(reason)}. Charge " <>
        "#{inspect(charge.charge_id)}: reconcile it by hand; it will not be retried."
    )

    held = hold_charge(invoice, charge, "not_recorded")

    # Booked meanwhile (the provider's webhook), there is nothing to alert about.
    if held != :already_recorded, do: Notifications.payment_failed(invoice, :not_recorded)

    held
  end

  defp lock_invoice(%Invoice{uuid: uuid}, repo) do
    from(i in Invoice, where: i.uuid == ^uuid, lock: "FOR UPDATE")
    |> repo.one()
  end

  # Before any charge: moving to the next period needs the plan, and that comes after.
  defp pay(%Subscription{subscription_type: nil} = locked, _invoice, _marked, opts, _repo) do
    opts[:declined].(locked, :no_plan)
  end

  # Paid since the invoice was found, or before: the money is in, nothing is charged.
  defp pay(%Subscription{} = locked, %Invoice{status: "paid"} = invoice, _marked, _opts, repo) do
    next_period(locked, invoice, repo)
  end

  # The money was given back: the period is closed, so the subscription moves on with no
  # charge. One set to cancel stays where it is, and ends.
  defp pay(
         %Subscription{} = locked,
         %Invoice{status: "void", metadata: %{"voided_by_refund" => %{}}} = invoice,
         _marked,
         _opts,
         repo
       ) do
    if Subscription.cancelling?(locked),
      do: {:ok, :skipped},
      else: next_period(locked, invoice, repo)
  end

  defp pay(%Subscription{} = locked, %Invoice{} = invoice, marked, opts, repo) do
    cond do
      # The last charge may have gone through: nothing charges it again until an admin
      # checked the provider.
      Invoice.payment_uncertain(invoice) != nil ->
        {:ok, :payment_uncertain}

      # The customer paid something for it that was not booked: a charge now would take
      # the money twice.
      payment_held?(invoice) ->
        _ = if marked.mark && marked.mark.resend?, do: leave_unanswered(invoice, marked.flag)
        {:ok, :payment_under_review}

      true ->
        charge_and_record(locked, invoice, marked, opts, repo)
    end
  end

  defp charge_and_record(locked, invoice, %{mark: mark} = marked, opts, repo) do
    request =
      (mark && mark.request) || new_request(invoice, locked, opts[:description])

    amount = Decimal.new(request["amount"])
    description = request["description"]

    case charge(locked, invoice, request, mark) do
      {:ok, charge_result} ->
        Process.put(@charged, taken(locked, invoice, amount, charge_result))
        record(locked, invoice, amount, charge_result, description, repo)

      {:error, {:unanswered, _reason}} ->
        unanswered(locked, invoice, marked, request)

      {:error, {:payment_uncertain, provider_reason} = reason} ->
        # From here on a failure must not fail the job: the money may be gone.
        Process.put(@charged, :in_doubt)

        {:ok, flagged} =
          Billing.put_payment_uncertain(invoice, locked.payment_method.provider, provider_reason)

        _ = keep_request(flagged, locked.payment_method.provider, request)

        {:uncertain, opts[:declined].(locked, reason)}

      {:error, reason} ->
        opts[:declined].(locked, reason)
    end
  end

  # With the request on the mark, "no payment was taken" moves the next charge on to
  # a key of its own.
  defp keep_request(%Invoice{} = flagged, "stripe", request) do
    write_mark(flagged, Map.put(Invoice.payment_uncertain(flagged), "request", request))
  end

  defp keep_request(%Invoice{}, _provider, _request), do: :ok

  # No attempt is counted and nobody is told: the next request is this one again. The
  # subscription is past due, so no renewal charges it and dunning asks.
  defp unanswered(locked, invoice, %{flag: flag}, request) do
    flag =
      flag ||
        %{"id" => UUIDv7.generate(), "provider" => "stripe", "request" => request}

    stored =
      leave_unanswered(invoice, Map.merge(%{"reason" => @unanswered, "at" => now_iso()}, flag))

    # Read again: the row is written from what it says now.
    _ = past_due_for_resend(lock_subscription(locked, RepoHelper.repo()), stored)
    {:unanswered, stored}
  end

  defp charge(%Subscription{payment_method: nil}, _invoice, _request, _mark) do
    {:error, :no_payment_method}
  end

  defp charge(%Subscription{payment_method: method} = subscription, invoice, request, mark) do
    result =
      with :ok <- ensure_chargeable(method, invoice) do
        Providers.charge_payment_method(method, Decimal.new(request["amount"]),
          currency: request["currency"],
          description: request["description"],
          invoice_uuid: invoice.uuid,
          idempotency_key: request["key"],
          metadata: %{invoice_uuid: invoice.uuid, subscription_uuid: subscription.uuid}
        )
      end

    answered(result, invoice, method.provider, mark)
  end

  # Stripe holds the key for another request: something was sent under it before, and
  # no repeat says what came of that. To an admin at once, first send or repeat.
  defp answered({:error, {:outcome_unknown, :idempotency_key_reused}}, _invoice, "stripe", _mark),
    do: {:error, {:payment_uncertain, :idempotency_key_reused}}

  # Whether Stripe's answer leaves the request to be repeated: no clear one the first
  # time, anything that does not settle it the next.
  defp answered({:error, reason} = refusal, invoice, "stripe", mark) do
    if unsettled?(mark, reason),
      do: {:error, {:unanswered, reason}},
      else: notify_refusal(refusal, invoice, "stripe")
  end

  defp answered(result, invoice, provider, _mark), do: notify_refusal(result, invoice, provider)

  defp unsettled?(%{resend?: true}, reason),
    do: reason not in @settling and not match?(%{"type" => "card_error"}, reason)

  defp unsettled?(_first, reason), do: match?({:outcome_unknown, _}, reason)

  # A held charge an admin dealt with (refunded, as likely as not) was made under this
  # period's key, and Stripe answers a repeated key with that same charge. Only dealt
  # with ones count: an entry added between an attempt and its retry must not move the
  # key, or Stripe takes the money twice. An open one stops the charge anyway.
  defp idempotency_key(%Invoice{} = invoice, %Subscription{} = subscription) do
    key = "#{invoice.uuid}-#{subscription.renewal_attempts}"

    dealt_with =
      Enum.count(Invoice.unbooked_payments(invoice), fn entry ->
        entry["reason"] != "second_payment" and is_binary(entry["resolved_at"])
      end)

    key = if dealt_with == 0, do: key, else: "#{key}-#{dealt_with}"

    # An admin found that a request left unanswered took no money: Stripe may still hold
    # its answer under that key, so the next one has a key of its own.
    case invoice.metadata["charge_keys_spent"] do
      spent when is_integer(spent) -> "#{key}-c#{spent}"
      _none -> key
    end
  end

  # What is kept of a charge that was taken. PayPal reports only an id.
  defp taken(locked, invoice, amount, charge_result) do
    %{
      provider: locked.payment_method.provider,
      charge_id: charge_result.provider_transaction_id || charge_result.id,
      payment_intent_id: charge_result.metadata[:payment_intent_id],
      amount: amount,
      currency: reported_currency(charge_result.currency, invoice),
      event_id: nil
    }
  end

  defp reported_currency(reported, _invoice) when is_binary(reported) and reported != "",
    do: reported

  defp reported_currency(_reported, invoice), do: invoice.currency

  defp notify_refusal({:error, reason} = refusal, invoice, provider) do
    if uncertain?(provider, reason) do
      {:error, {:payment_uncertain, reason}}
    else
      notify_refusal(refusal, invoice)
    end
  end

  defp notify_refusal(charged, _invoice, _provider), do: charged

  defp notify_refusal({:error, reason} = refusal, invoice) do
    _ = Notifications.payment_failed(invoice, reason)
    refusal
  end

  defp ensure_chargeable(%PaymentMethod{} = method, %Invoice{} = invoice) do
    cond do
      not PaymentMethod.usable?(method) -> {:error, :payment_method_not_usable}
      not Invoice.payable?(invoice) -> {:error, :invoice_not_payable}
      true -> :ok
    end
  end

  defp record(locked, invoice, amount, charge_result, description, repo) do
    if currency_matches?(charge_result.currency, invoice.currency) do
      book(locked, invoice, amount, charge_result, description, repo)
    else
      Logger.error(
        "Charged #{amount} #{code(charge_result.currency)} for invoice #{invoice.invoice_number} " <>
          "(#{invoice.currency}): not booked, held for an admin. Refund it at the provider " <>
          "or record it by hand; it will not be retried."
      )

      repo.rollback({:currency_mismatch, Process.get(@charged)})
    end
  end

  # A provider that reports no currency is taken at the invoice's.
  defp currency_matches?(reported, expected) when is_binary(reported) and reported != "",
    do: String.upcase(reported) == String.upcase(to_string(expected))

  defp currency_matches?(_reported, _expected), do: true

  # Never raises: see keeping_the_charge/1.
  defp hold_charge(invoice, charge, reason) do
    case Billing.record_unbooked_payment(invoice, charge, reason) do
      {:ok, :already_recorded} -> :already_recorded
      {:ok, _invoice} -> :held
      {:error, error} -> not_held(invoice, charge, error)
    end
  catch
    kind, value -> not_held(invoice, charge, failure(kind, value))
  end

  defp not_held(invoice, charge, error) do
    Logger.error(
      "Could not keep the charge #{inspect(charge.charge_id)} on invoice " <>
        "#{invoice.uuid}: #{brief(error)}"
    )

    :not_held
  end

  defp book(locked, invoice, amount, charge_result, description, repo) do
    # `charge_result` is a `%ChargeResult{}` struct and `provider_data` is a `:map`
    # column - the context sanitizes it, because a struct survives Ecto's cast and
    # dump and only blows up in the JSON encoder, i.e. after the card is charged.
    attrs = %{
      amount: amount,
      payment_method: locked.payment_method.provider,
      description: description,
      provider_transaction_id: charge_result.provider_transaction_id,
      provider_data: charge_result
    }

    case Billing.record_payment(invoice, attrs, nil) do
      {:ok, _transaction} ->
        with {:ok, renewed} <- next_period(locked, invoice, repo) do
          {:paid, renewed, amount}
        end

      {:error, reason} ->
        # The money LEFT the customer's account and the ledger has no row for it. The
        # refusal aborted this transaction, so only a rollback is left from here.
        Logger.error(
          "Payment for invoice #{invoice.invoice_number} refused by the ledger: " <>
            brief(reason)
        )

        repo.rollback({:charged_not_recorded, reason})
    end
  end

  @doc """
  The billing length an invoice was made for: `{:ok, interval, count}`,
  `:unrecorded` for an invoice that does not say (made before the length was
  stored), or `:unusable` when what it says is not a length.
  """
  @spec billed_length(Invoice.t()) ::
          {:ok, String.t(), pos_integer()} | :unrecorded | :unusable
  def billed_length(%Invoice{metadata: metadata}) do
    case Map.take(metadata || %{}, ["interval", "interval_count"]) do
      %{"interval" => interval, "interval_count" => count}
      when is_integer(count) and count > 0 and count <= @max_interval_count ->
        if interval in SubscriptionType.intervals(),
          do: {:ok, interval, count},
          else: :unusable

      recorded when map_size(recorded) == 0 ->
        :unrecorded

      _ ->
        :unusable
    end
  end

  # What the period moves by: the length its invoice was made for. Without one, the
  # plan's, as it is now. Never raises: the money may already be taken.
  defp billed_plan(nil, plan), do: plan

  defp billed_plan(%Invoice{} = invoice, plan) do
    case billed_length(invoice) do
      {:ok, interval, count} ->
        %SubscriptionType{interval: interval, interval_count: count}

      :unrecorded ->
        plan

      :unusable ->
        Logger.warning(
          "Invoice #{invoice.uuid} records no usable billing length " <>
            "(#{inspect(Map.take(invoice.metadata, ["interval", "interval_count"]))}); " <>
            "the period moves by the subscription type's."
        )

        plan
    end
  end

  # The next period starts where this one ended, but never ends in the past: a
  # subscription paused past its period end and resumed (or one the renewal run missed
  # for a while) is charged once and moves to the first end still ahead, on the same
  # billing day. Paused time is not billed afterwards: no charge per missed interval.
  defp next_period(%Subscription{subscription_type: plan} = subscription, invoice, repo) do
    next =
      invoice
      |> billed_plan(plan)
      |> next_end_ahead(DateTime.to_date(subscription.current_period_end))

    subscription
    |> Subscription.activate_changeset(DateTime.new!(next, ~T[00:00:00], "Etc/UTC"))
    |> repo.update()
    |> note_change(subscription)
  end

  @doc false
  # The first end after `from` that is later than today. Public for its tests.
  @spec next_end_ahead(SubscriptionType.t(), Date.t(), Date.t()) :: Date.t()
  def next_end_ahead(plan, from, today \\ Date.utc_today()) do
    next = SubscriptionType.next_billing_date(plan, from)

    cond do
      Date.compare(next, today) == :gt -> next
      # A plan that does not move the date (no interval count) would never get there.
      Date.compare(next, from) != :gt -> next
      true -> next_end_ahead(plan, next, today)
    end
  end
end
