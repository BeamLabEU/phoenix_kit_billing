defmodule PhoenixKitBilling.CheckoutClosing do
  @moduledoc false
  # An open hosted checkout takes the money for its invoice for as long as it lives,
  # whatever else happened to the invoice meanwhile. This closes it: before a charge
  # (`before_charge/1`), before a subscription is ended over it (`before_end/1`), before
  # another link is made (`before_new_session/2`), on a void (`before_void/2`,
  # `after_refund_void/1`), after a payment is recorded (`after_payment/2`) and after a
  # payment is held or a charge is in doubt (`after_hold/2`).
  #
  # `metadata["checkout"]` is the session handed out last; `["checkout"]["earlier"]`
  # keeps the ones it replaced that could not be closed. Every record without
  # `"closed_at"` is asked about, past its expiry too: a session paid before it
  # expired looks expired here while its webhook is still on the way.
  #
  # Only the provider's own word closes a session. One it cannot give - switched off,
  # keys that do not know the session, a request that fails or crashes - leaves it
  # unknown, never unpaid; three days past the session's expiry an admin has to look.
  #
  # The provider is asked outside any transaction, and what came of it is written to
  # the session's record under the invoice's row lock. After a record was made,
  # nothing here fails: the record stands whatever the provider says, and a session
  # that could not be closed is logged, shown on the invoice (`"close_failed_at"`) and
  # told to the admins.

  import Ecto.Query
  import PhoenixKitBilling.LogBrief

  alias PhoenixKit.RepoHelper
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, LockWait, Notifications, Providers}

  require Logger

  # What `put_payment_uncertain/3` stores for a session the customer paid through,
  # and for one that could not be asked about in time.
  @waiting_reasons [inspect(:checkout_completed), inspect(:checkout_unanswered)]
  # The closed records whose payment may still be reported.
  @unsettled ["completed", "unanswered"]

  # Stripe redelivers a webhook for up to three days, so for that long past a
  # session's expiry "no answer" is not taken for "not paid".
  @webhook_window_seconds 3 * 24 * 3600
  # A session recorded without an expiry is taken to live as long as Stripe's do.
  @session_lifetime_seconds 24 * 3600
  # How long the closing after a record waits for the provider: the record already
  # stands, and an admin or a webhook is waiting for the answer.
  @close_timeout_ms 5_000

  @typedoc """
  What closing a session came to: `:closed` (it can no longer be paid),
  `:not_supported` (the provider cannot close its sessions), `:completed` (the
  customer paid through it already) or `{:error, reason}` (not known: it may still be
  open, or be paid).
  """
  @type outcome :: :closed | :not_supported | :completed | {:error, term()}

  # -- the records ------------------------------------------------------------------

  @doc "Every recorded session, the one handed out last first."
  @spec records(map() | nil) :: [map()]
  def records(%{"checkout" => %{} = current}),
    do: [current | List.wrap(current["earlier"])]

  def records(_metadata), do: []

  @doc "The recorded sessions billing has not closed, expired ones included."
  @spec unclosed(map() | nil) :: [map()]
  def unclosed(metadata) do
    Enum.filter(records(metadata), fn record ->
      is_binary(record["provider_session_id"]) and is_nil(record["closed_at"])
    end)
  end

  @doc "`metadata` with `fun` applied to the record of `session_id`, wherever it is."
  @spec update_record(map(), String.t(), (map() -> map())) :: map()
  def update_record(%{"checkout" => %{} = current} = metadata, session_id, fun) do
    change = fn
      %{"provider_session_id" => ^session_id} = record -> fun.(record)
      record -> record
    end

    current = change.(current)

    current =
      case current do
        %{"earlier" => earlier} -> Map.put(current, "earlier", Enum.map(earlier, change))
        _ -> current
      end

    Map.put(metadata, "checkout", current)
  end

  def update_record(metadata, _session_id, _fun), do: metadata

  @doc """
  `metadata` with `new` as the session handed out, and the earlier ones that still
  matter beside it: those not closed, and those the customer completed (their
  payment may yet fail). Closed ones are dropped, so the list does not grow.
  """
  @spec replace(map(), map()) :: map()
  def replace(metadata, %{"provider_session_id" => id} = new) do
    earlier =
      metadata
      |> records()
      |> Enum.map(&Map.delete(&1, "earlier"))
      |> Enum.reject(fn record ->
        record["provider_session_id"] == id or
          (is_binary(record["closed_at"]) and record["closed_reason"] != "completed")
      end)

    checkout = if earlier == [], do: new, else: Map.put(new, "earlier", earlier)
    Map.put(metadata, "checkout", checkout)
  end

  @doc "`record` marked closed for `reason`, unless it already is."
  @spec closed(map(), String.t()) :: map()
  def closed(%{"closed_at" => at} = record, _reason) when is_binary(at), do: record

  def closed(record, reason) do
    Map.merge(record, %{
      "closed_at" => DateTime.to_iso8601(UtilsDate.utc_now()),
      "closed_reason" => reason
    })
  end

  @doc """
  `metadata` with the record of `session_id` marked expired on the provider's word,
  where that answers a question: the session was open, or closed because nobody could
  say what became of it. `:unchanged` otherwise - not on record, or settled already, as
  for an event delivered again or one about a session replaced long ago.
  """
  @spec expire_record(map() | nil, String.t()) :: {:ok, map()} | :unchanged
  def expire_record(metadata, session_id) do
    case Enum.find(records(metadata), &(&1["provider_session_id"] == session_id)) do
      # Closed for want of an answer, or by a void that was then refused: still a
      # question the provider's word answers.
      %{"closed_reason" => reason} when reason in ["unanswered", "void_refused"] ->
        {:ok, update_record(metadata, session_id, &Map.put(&1, "closed_reason", "expired"))}

      %{} = record ->
        if is_binary(record["closed_at"]),
          do: :unchanged,
          else: {:ok, update_record(metadata, session_id, &closed(&1, "expired"))}

      nil ->
        :unchanged
    end
  end

  @doc "Whether no recorded session can still turn out to have taken money."
  @spec nothing_awaited?(map() | nil) :: boolean()
  def nothing_awaited?(metadata) do
    unclosed(metadata) == [] and
      not Enum.any?(records(metadata), &(&1["closed_reason"] in @unsettled))
  end

  # When the session stops taking money, or nil when the record does not say.
  defp ends_at(record) do
    parse(record["expires_at"]) ||
      case parse(record["created_at"]) do
        nil -> nil
        made -> DateTime.add(made, @session_lifetime_seconds)
      end
  end

  defp parse(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, parsed, _} -> parsed
      _ -> nil
    end
  end

  defp parse(_at), do: nil

  defp past?(nil, _seconds), do: true

  defp past?(at, seconds),
    do: DateTime.compare(DateTime.add(at, seconds), UtilsDate.utc_now()) != :gt

  defp expired?(record), do: past?(ends_at(record), 0)

  # Whether a payment through the session may still be reported.
  defp awaited?(record), do: not past?(ends_at(record), @webhook_window_seconds)

  # -- asking the provider ----------------------------------------------------------

  defp ask(%{"provider" => provider, "provider_session_id" => id}),
    do: close_at_provider(provider, id)

  # Written by hand, without a provider: nothing to ask.
  defp ask(_record), do: :not_supported

  # A provider name this release does not know raises in the registry: caught, like
  # any other request that cannot be made.
  defp close_at_provider(provider, session_id) do
    case expire(provider, session_id) do
      :ok ->
        :closed

      {:error, :not_supported} ->
        :not_supported

      {:error, reason} when reason in [:provider_not_available, :provider_not_found] ->
        {:error, :provider_unavailable}

      {:error, :checkout_completed} ->
        :completed

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    # Its name only: the message of an exception may quote the provider.
    exception -> {:error, {:raised, exception.__struct__}}
  catch
    kind, _reason -> {:error, {kind, :checkout_request_failed}}
  end

  # A provider this release no longer has is as unavailable as one switched off.
  defp expire(provider, session_id) do
    if Providers.provider_exists?(provider),
      do: Providers.expire_checkout_session(provider, session_id),
      else: {:error, :provider_not_found}
  end

  # `ask/1` that gives up.
  defp ask_briefly(record) do
    timeout =
      Application.get_env(:phoenix_kit_billing, :checkout_close_timeout_ms, @close_timeout_ms)

    task = Task.async(fn -> ask(record) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, outcome} -> outcome
      _no_answer -> {:error, :timeout}
    end
  end

  @doc """
  Closes the invoice's recorded sessions before the invoice is charged another way.

    * `{:ok, session_ids}` - the charge may go on;
    * `{:completed, records}` - the customer has paid through one, and the charge
      must not happen;
    * `{:unanswered, records}` - the provider could not say for three days past a
      session's expiry whether it was paid: an admin has to look;
    * `{:error, :checkout_open}` - it cannot say yet, so not this time.
  """
  @spec before_charge(Invoice.t()) ::
          {:ok, [String.t()]}
          | {:completed, [map()]}
          | {:unanswered, [map()]}
          | {:error, :checkout_open}
  def before_charge(%Invoice{} = invoice) do
    asked = ask_all(invoice)

    cond do
      (completed = with_answer(asked, :completed)) != [] -> {:completed, completed}
      (unanswered = with_answer(asked, :unanswered)) != [] -> {:unanswered, unanswered}
      with_answer(asked, :open) != [] -> {:error, :checkout_open}
      true -> {:ok, Enum.map(asked, fn {record, _} -> record["provider_session_id"] end)}
    end
  end

  @doc """
  Before a subscription is ended over this invoice (dunning's attempt cap or grace
  period): as `before_charge/1`, but no answer counts as unanswered at once, as there
  is no later run to ask again. `:ok` when nothing may have been paid.
  """
  @spec before_end(Invoice.t()) :: :ok | {:completed, [map()]} | {:unanswered, [map()]}
  def before_end(%Invoice{} = invoice) do
    asked = ask_all(invoice)

    cond do
      (completed = with_answer(asked, :completed)) != [] ->
        {:completed, completed}

      (silent = with_answer(asked, :unanswered) ++ with_answer(asked, :open)) != [] ->
        {:unanswered, silent}

      true ->
        :ok
    end
  end

  defp ask_all(%Invoice{} = invoice),
    do: Enum.map(unclosed(invoice.metadata), &{&1, ask_before_charge(invoice, &1)})

  defp with_answer(asked, answer), do: for({record, ^answer} <- asked, do: record)

  defp ask_before_charge(invoice, record) do
    %{"provider_session_id" => id} = record

    case ask(record) do
      :closed ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, "charge")
        :ok

      :not_supported ->
        :ok

      :completed ->
        :completed

      {:error, reason} ->
        close_failed(invoice, record["provider"], id, reason)
        if awaited?(record), do: :open, else: :unanswered
    end
  end

  @doc """
  Before a new session is made for the invoice: the recorded ones are closed, so that
  there is one link to pay through. One the customer has paid through stops the new one
  (`{:error, :payment_under_review}`, the invoice flagged). While the provider cannot say
  about one, no new link is made: the link already out is handed out again
  (`{:reuse, url}`) while it has not expired and asks for what is due, else
  `{:error, :payment_service_unanswered}`; three days past its expiry the invoice goes to
  an admin. `{:ok, asked}` holds the answer for each session asked about (id => outcome),
  so that `after_new_session/3` does not ask them again.
  """
  @spec before_new_session(Invoice.t(), atom() | String.t()) ::
          {:ok, %{String.t() => term()}}
          | {:reuse, String.t()}
          | {:error, :payment_under_review | :payment_service_unanswered}
  def before_new_session(%Invoice{} = invoice, provider) do
    if RepoHelper.repo().in_transaction?() do
      {:ok, %{}}
    else
      asked = Enum.map(unclosed(invoice.metadata), &{&1, ask_to_replace(invoice, &1)})
      completed = with_answer(asked, :completed)
      silent = for {record, {:error, _}} <- asked, do: record
      unanswered = Enum.reject(silent, &awaited?/1)

      cond do
        completed != [] ->
          stop_new_session(invoice.uuid, &flag_completed(&1, completed))

        unanswered != [] ->
          stop_new_session(invoice.uuid, &flag_unanswered(&1, unanswered))

        silent != [] ->
          hand_out_again(invoice, provider, silent)

        true ->
          {:ok,
           Map.new(asked, fn {record, answer} -> {record["provider_session_id"], answer} end)}
      end
    end
  end

  # A second link beside one that may be paid could be paid as well.
  defp hand_out_again(%Invoice{} = invoice, provider, records) do
    due = invoice |> Invoice.remaining_amount() |> Decimal.to_string()

    reusable =
      Enum.find(records, fn record ->
        is_binary(record["url"]) and record["provider"] == to_string(provider) and
          record["amount_due"] == due and record["currency"] == invoice.currency and
          not expired?(record)
      end)

    case reusable do
      %{"url" => url} -> {:reuse, url}
      nil -> {:error, :payment_service_unanswered}
    end
  end

  @doc """
  After `new_id` was recorded: the sessions it replaced are closed (`asked` were tried
  just before, `before_new_session/2`). Where one was paid through meanwhile
  (`{:error, :payment_under_review}`) or cannot be asked about
  (`{:error, :payment_service_unanswered}`), the new one is not handed out.

  When another session was recorded since, that one's own call closes this one and the
  rest: closing it from here as well would leave the customer two dead links.
  """
  @spec after_new_session(Invoice.t(), String.t(), %{String.t() => term()}) ::
          :ok | {:error, :payment_under_review | :payment_service_unanswered}
  def after_new_session(%Invoice{uuid: uuid}, new_id, asked) do
    repo = RepoHelper.repo()

    with false <- repo.in_transaction?(),
         %Invoice{metadata: %{"checkout" => %{"provider_session_id" => ^new_id}}} = invoice <-
           repo.get(Invoice, uuid) do
      {new, replaced} =
        invoice.metadata
        |> unclosed()
        |> Enum.split_with(&(&1["provider_session_id"] == new_id))

      answered =
        Enum.map(replaced, fn %{"provider_session_id" => id} = record ->
          {record, Map.get_lazy(asked, id, fn -> ask_to_replace(invoice, record) end)}
        end)

      completed = with_answer(answered, :completed)

      cond do
        completed != [] ->
          take_back(invoice, new)
          stop_new_session(uuid, &flag_completed(&1, completed))

        Enum.any?(answered, &match?({_, {:error, _}}, &1)) ->
          take_back(invoice, new)
          {:error, :payment_service_unanswered}

        true ->
          # A provider that cannot close its sessions: superseded, left to expire. Only
          # now that the new one is there.
          for {%{"provider_session_id" => id}, :not_supported} <- answered,
              do: Billing.mark_checkout_session_closed(uuid, id, "replaced")

          :ok
      end
    else
      _ -> :ok
    end
  end

  # The new session is not handed out: closed if it can be, and its link forgotten, so
  # that nobody is given it later.
  defp take_back(invoice, new) do
    Enum.each(new, fn %{"provider_session_id" => id} = record ->
      ask_to_replace(invoice, record)
      change_record(invoice.uuid, id, &Map.delete(&1, "url"))
    end)
  end

  defp ask_to_replace(invoice, record) do
    %{"provider_session_id" => id} = record

    case ask(record) do
      :closed ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, "replaced")
        :closed

      # Other keys or another account, a provider switched off or gone: the customer
      # must still be able to pay. The old one stays on record, and a later charge
      # asks about it.
      {:error, reason} when reason in [:checkout_not_found, :provider_unavailable] ->
        close_failed(invoice, record["provider"], id, reason)
        :unknown

      {:error, reason} = error ->
        close_failed(invoice, record["provider"], id, reason)
        error

      left ->
        left
    end
  end

  defp stop_new_session(uuid, flag) do
    flag_and_tell(uuid, flag)
    {:error, :payment_under_review}
  end

  # `flag` on the locked invoice; admins are told when it flagged it.
  defp flag_and_tell(uuid, flag) do
    repo = RepoHelper.repo()

    {:ok, result} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        case lock_invoice(uuid, repo) do
          nil -> :settled
          locked -> flag.(locked)
        end
      end)

    with {:flagged, flagged} <- result,
         do: Notifications.payment_failed(flagged, :payment_uncertain)

    result
  end

  @doc """
  Before the invoice is voided: every recorded session is closed, past its expiry too.
  `{:ok, %{id => :closed | :left_open}}`, or the refusal: `:checkout_completed` when one
  was paid through (the invoice flagged, so an admin sees why and can void it anyway), `{:checkout_not_closed, reason}` while the provider cannot say and,
  three days past a session's expiry, `:payment_under_review` with the invoice flagged -
  `anyway?` (`void_under_review`) voids it then.
  """
  @spec before_void(Invoice.t(), boolean()) ::
          {:ok, %{String.t() => :closed | :left_open}}
          | {:error, :checkout_completed | :payment_under_review | {:checkout_not_closed, term()}}
  def before_void(%Invoice{} = invoice, anyway?) do
    asked = Enum.map(unclosed(invoice.metadata), &{&1, ask(&1)})
    answers = Map.new(asked, fn {record, answer} -> {record["provider_session_id"], answer} end)

    with {:error, _} = refusal <- decide_void(invoice, asked, anyway?) do
      keep_closed(invoice.uuid, answers)
      refusal
    end
  end

  @doc """
  After a void that was refused: the sessions the provider confirmed closed on the way
  take no more money, so their records say so, or their dead pages would go on being
  handed out. `answers` is what `before_void/2` got for each session.
  """
  @spec keep_closed(String.t(), %{String.t() => term()}) :: :ok
  def keep_closed(invoice_uuid, answers) do
    for {id, :closed} <- answers,
        do: Billing.mark_checkout_session_closed(invoice_uuid, id, "void_refused")

    :ok
  end

  defp decide_void(invoice, asked, anyway?) do
    silent = for {record, {:error, reason}} <- asked, do: {record, reason}
    {open, unanswered} = Enum.split_with(silent, fn {record, _} -> awaited?(record) end)

    cond do
      (completed = with_answer(asked, :completed)) != [] ->
        _ = flag_and_tell(invoice.uuid, &flag_completed(&1, completed))
        {:error, :checkout_completed}

      open != [] ->
        [{record, reason} | _] = open
        not_voided(invoice, record, reason)

      unanswered != [] and not anyway? ->
        hold_void(invoice, unanswered)

      true ->
        {:ok,
         Map.new(asked, fn {record, answer} ->
           {record["provider_session_id"], left_by_void(invoice, record, answer)}
         end)}
    end
  end

  defp not_voided(invoice, record, reason) do
    Logger.warning(
      "Invoice #{invoice.invoice_number} not voided: its #{record["provider"]} checkout " <>
        "session could not be closed: #{brief(reason)}"
    )

    {:error, {:checkout_not_closed, reason}}
  end

  defp hold_void(invoice, unanswered) do
    records = Enum.map(unanswered, fn {record, _} -> record end)

    case flag_and_tell(invoice.uuid, &flag_unanswered(&1, records)) do
      {:flagged, _} ->
        {:error, :payment_under_review}

      # Nothing is due on it to hold.
      :settled ->
        [{record, reason} | _] = unanswered
        not_voided(invoice, record, reason)
    end
  end

  defp left_by_void(_invoice, _record, :closed), do: :closed

  # Voided although nobody could say what became of it (`void_under_review`): the
  # payment-after-void trail is the backstop.
  defp left_by_void(invoice, record, {:error, reason}) do
    Logger.warning(
      "Invoice #{invoice.invoice_number} voided with its #{record["provider"]} checkout " <>
        "session left open: #{brief(reason)}"
    )

    :left_open
  end

  defp left_by_void(_invoice, _record, _answer), do: :left_open

  @doc """
  After a refund that voided the invoice: its recorded sessions are closed. The refund
  stands whatever they answer; one that was paid through, or cannot be asked about
  three days past its expiry, is marked on the invoice for an admin.
  """
  @spec after_refund_void(Invoice.t()) :: :ok
  def after_refund_void(%Invoice{uuid: uuid}),
    do: outside_transaction(uuid, &close_after_refund_void/1)

  defp close_after_refund_void(%Invoice{} = invoice) do
    asked = Enum.map(unclosed(invoice.metadata), &{&1, ask(&1)})

    Enum.each(asked, fn
      {%{"provider_session_id" => id}, :closed} ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, "voided")

      {record, :completed} ->
        warn_open_after_void(invoice, record, :checkout_completed)

      {record, {:error, reason}} ->
        warn_open_after_void(invoice, record, reason)

        # Still payable: admins hear of it, and the invoice shows it.
        if not expired?(record) do
          note_close_failed(invoice.uuid, record["provider_session_id"])
          Notifications.payment_failed(invoice, :checkout_not_closed)
        end

      _ ->
        :ok
    end)

    completed = with_answer(asked, :completed)
    unanswered = for {record, {:error, _}} <- asked, not awaited?(record), do: record

    if completed != [] or unanswered != [],
      do: flag_and_tell(invoice.uuid, &mark_void(&1, completed, unanswered))
  end

  defp warn_open_after_void(invoice, record, reason) do
    Logger.warning(
      "Invoice #{invoice.invoice_number} was voided by a full refund with its " <>
        "#{record["provider"]} checkout session #{record["provider_session_id"]} still " <>
        "open: #{brief(reason)}"
    )
  end

  # On the locked, void invoice: nothing is due on it, so `flag/4` would leave no mark.
  defp mark_void(%Invoice{} = locked, completed, unanswered) do
    completed = still_open(locked, completed)
    unanswered = still_open(locked, unanswered)

    if completed == [] and unanswered == [],
      do: :settled,
      else: put_void_mark(locked, completed, unanswered)
  end

  defp put_void_mark(locked, completed, unanswered) do
    locked =
      locked
      |> close_records(completed, "completed")
      |> close_records(unanswered, "unanswered")

    if Invoice.payment_uncertain(locked) do
      :settled
    else
      reason = if completed == [], do: :checkout_unanswered, else: :checkout_completed
      [%{"provider" => provider} | _] = completed ++ unanswered
      {:ok, flagged} = Billing.put_payment_uncertain(locked, provider, reason)
      {:flagged, flagged}
    end
  end

  defp close_records(%Invoice{} = locked, records, closed_reason) do
    Enum.reduce(records, locked, fn %{"provider_session_id" => id}, invoice ->
      put_checkout(invoice, id, &closed(&1, closed_reason))
    end)
  end

  @doc """
  After money was recorded on the invoice: its open session would take it again, or
  asks for an amount that is no longer due. `booked` is the ledger row, which may be
  the session's own payment.
  """
  @spec after_payment(String.t(), struct() | nil) :: :ok
  def after_payment(invoice_uuid, booked \\ nil) do
    outside_transaction(invoice_uuid, fn invoice ->
      case paid_through(invoice, booked && booked.provider_data) do
        nil ->
          close(invoice, "payment_received", &paid_another_way/2)
          if invoice.status == "paid", do: drop_completed_flag(invoice.uuid)

        id ->
          Billing.mark_checkout_session_closed(invoice.uuid, id, "paid")
          drop_completed_flag(invoice.uuid)
          close_rest(invoice.uuid, "payment_received", &paid_another_way/2)
      end
    end)
  end

  @doc """
  After a payment was held for an admin, or a charge came to be in doubt: the
  customer may have paid already, so the session is not left for them to pay
  through. `charge` may name the session the held payment came through
  (`:session_id`). A session already paid through is left as it is: the next charge
  asks again, and hands the invoice to an admin.
  """
  @spec after_hold(String.t(), map()) :: :ok
  def after_hold(invoice_uuid, charge) do
    outside_transaction(invoice_uuid, fn invoice ->
      left_as_is = fn _invoice, _checkout -> :ok end

      case paid_through(invoice, charge) do
        nil ->
          close(invoice, "payment_held", left_as_is)

        id ->
          Billing.mark_checkout_session_closed(invoice.uuid, id, "paid")
          # The session's money is here: what is held says so, not the wait for it.
          drop_completed_flag(invoice.uuid)
          close_rest(invoice.uuid, "payment_held", left_as_is)
      end
    end)
  end

  @doc """
  On the invoice under its row lock: the customer paid through the sessions of
  `records`, and the webhook has not said so yet. They take no more money, so they are
  marked closed; an invoice with something still due is flagged as a charge that may
  have gone through, which nothing charges or offers to pay until the webhook books the
  payment or an admin checked the provider. `{:flagged, invoice}` or `:settled`
  (nothing left due).
  """
  @spec flag_completed(Invoice.t(), [map()]) :: {:flagged, Invoice.t()} | :settled
  def flag_completed(%Invoice{} = locked, records),
    do: flag(locked, records, {records, "completed"}, :checkout_completed)

  @doc """
  As `flag_completed/2`, for sessions the provider could not be asked about: they may
  have been paid, and only an admin can say. One whose payment may still be reported
  (dunning's end does not wait for that) stays on record, to be asked about again.
  """
  @spec flag_unanswered(Invoice.t(), [map()]) :: {:flagged, Invoice.t()} | :settled
  def flag_unanswered(%Invoice{} = locked, records) do
    past = Enum.reject(records, &awaited?/1)
    flag(locked, records, {past, "unanswered"}, :checkout_unanswered)
  end

  defp flag(%Invoice{} = locked, records, {closing, closed_reason}, reason) do
    case still_open(locked, records) do
      [] ->
        :settled

      open ->
        closing = Enum.filter(closing, &(&1 in open))
        flag_open(close_records(locked, closing, closed_reason), open, reason)
    end
  end

  defp flag_open(locked, records, reason) do
    cond do
      not Invoice.payable?(locked) or not Decimal.positive?(Invoice.remaining_amount(locked)) ->
        :settled

      Invoice.payment_uncertain(locked) != nil ->
        {:flagged, locked}

      true ->
        {:ok, flagged} =
          Billing.put_payment_uncertain(locked, hd(records)["provider"], reason)

        {:flagged, flagged}
    end
  end

  # Those of `records` still in question on the locked row: the provider was asked
  # without it, and a webhook may have booked, held or failed the payment since.
  defp still_open(%Invoice{} = locked, records) do
    current = records(locked.metadata)

    Enum.filter(records, fn %{"provider_session_id" => id} ->
      case Enum.find(current, &(&1["provider_session_id"] == id)) do
        nil -> false
        record -> record["closed_reason"] in [nil | @unsettled]
      end
    end)
  end

  @doc """
  The provider says the payment of a session the customer completed failed: nothing
  was taken through it, so the invoice waiting on it alone can be charged or paid
  again.
  """
  @spec payment_failed(String.t(), String.t()) :: :ok
  def payment_failed(invoice_uuid, session_id) do
    outside_transaction(invoice_uuid, fn _invoice ->
      with {:ok, %Invoice{} = invoice} <- note_failed(invoice_uuid, session_id),
           false <- waiting_on_another?(invoice),
           %{"reason" => reason} when reason in @waiting_reasons <-
             Invoice.payment_uncertain(invoice) do
        Billing.release_failed_checkout(invoice)
      end
    end)
  end

  # The record of a completed session says its payment failed; `:none` when there is
  # no such record.
  defp note_failed(invoice_uuid, session_id) do
    repo = RepoHelper.repo()

    {:ok, result} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        with %Invoice{} = locked <- lock_invoice(invoice_uuid, repo),
             %{"closed_reason" => reason}
             when reason in ["payment_failed" | @unsettled] <-
               Enum.find(records(locked.metadata), &(&1["provider_session_id"] == session_id)) do
          {:ok, put_checkout(locked, session_id, &Map.put(&1, "closed_reason", "payment_failed"))}
        else
          _ -> :none
        end
      end)

    result
  end

  defp waiting_on_another?(%Invoice{} = invoice),
    do: Enum.any?(records(invoice.metadata), &(&1["closed_reason"] in @unsettled))

  @doc """
  `metadata` once the wait for its sessions is over (the money booked, or an admin
  found there is none): they are not waited for again, and the next link drops them.
  """
  @spec settled(map()) :: map()
  def settled(metadata) do
    metadata
    |> records()
    |> Enum.filter(&(&1["closed_reason"] in @unsettled))
    |> Enum.reduce(metadata, fn %{"provider_session_id" => id}, acc ->
      update_record(acc, id, &Map.put(&1, "closed_reason", "checked"))
    end)
  end

  @doc """
  Before an admin's "no payment was taken" is accepted: every session still on record
  as open and still payable is closed at its provider. One past its expiry takes no
  money any more and is not asked about.

  `{:ok, paid}` closes the records here, so that nothing waits for them again, except
  `paid`, the sessions the customer turns out to have paid through
  (`flag_paid/2` then). `{:error, {:checkout_still_open, until}}` when the provider
  does not answer for one that can still be paid: accepted, the admin's word would let
  the invoice be charged while its page still takes money.
  """
  @spec before_no_payment(Invoice.t()) ::
          {:ok, [map()]} | {:error, {:checkout_still_open, DateTime.t()}}
  def before_no_payment(%Invoice{} = invoice) do
    {gone, live} = Enum.split_with(unclosed(invoice.metadata), &expired?/1)
    asked = Enum.map(live, &{&1, ask_outside_transaction(&1)})

    for({record, {:error, _}} <- asked, do: ends_at(record))
    |> case do
      [] ->
        closed = for {record, answer} <- asked, answer != :completed, do: record

        Enum.each(gone ++ closed, fn %{"provider_session_id" => id} ->
          change_record(invoice.uuid, id, &closed(&1, "checked"))
        end)

        {:ok, with_answer(asked, :completed)}

      open ->
        {:error, {:checkout_still_open, Enum.max(open, DateTime)}}
    end
  end

  # A caller's transaction holds rows: the provider is not asked, so it has not said.
  defp ask_outside_transaction(record) do
    if RepoHelper.repo().in_transaction?(),
      do: {:error, :in_transaction},
      else: ask_briefly(record)
  end

  @doc "Flags the invoice for the sessions that turned out paid: `paid` of `before_no_payment/1`."
  @spec flag_paid(String.t(), [map()]) :: :ok
  def flag_paid(_invoice_uuid, []), do: :ok

  def flag_paid(invoice_uuid, paid) do
    outside_transaction(invoice_uuid, fn _invoice ->
      flag_and_tell(invoice_uuid, &flag_completed(&1, paid))
    end)
  end

  @doc "Whether this flag is for a session the customer paid through."
  @spec completed?(map() | nil) :: boolean()
  def completed?(%{"reason" => reason}), do: reason == inspect(:checkout_completed)
  def completed?(_flag), do: false

  @doc "The sessions recorded as paid through, for an admin to look up."
  @spec completed_sessions(map() | nil) :: [String.t()]
  def completed_sessions(metadata) do
    for %{"closed_reason" => "completed", "provider_session_id" => id} <- records(metadata),
        do: id
  end

  @doc "Whether this `metadata[\"payment_uncertain\"]` is for a session nobody could ask about."
  @spec unanswered?(map() | nil) :: boolean()
  def unanswered?(%{"reason" => reason}), do: reason == inspect(:checkout_unanswered)
  def unanswered?(_flag), do: false

  @doc "Whether this flag waits for a checkout session (`settled/1` then applies)."
  @spec waits_for_checkout?(map() | nil) :: boolean()
  def waits_for_checkout?(%{"reason" => reason}), do: reason in @waiting_reasons
  def waits_for_checkout?(_flag), do: false

  # ============================================

  defp close(%Invoice{} = invoice, closed_reason, completed) do
    Enum.each(unclosed(invoice.metadata), &close_one(invoice, &1, closed_reason, completed))
  end

  # The other sessions, read again after one of them was marked.
  defp close_rest(invoice_uuid, closed_reason, completed) do
    with %Invoice{} = invoice <- RepoHelper.repo().get(Invoice, invoice_uuid),
         do: close(invoice, closed_reason, completed)
  end

  defp close_one(invoice, %{"provider" => provider} = record, closed_reason, completed) do
    %{"provider_session_id" => id} = record

    case ask_briefly(record) do
      :closed ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, closed_reason)

      :not_supported ->
        :ok

      :completed ->
        completed.(invoice, record)

      # Past its expiry it takes no more money: the next charge asks again.
      {:error, reason} ->
        if expired?(record) do
          Logger.warning(
            "Invoice #{invoice.invoice_number}: no answer about its expired #{provider} " <>
              "checkout session #{id}: #{brief(reason)}"
          )
        else
          close_failed(invoice, provider, id, reason)
          Notifications.payment_failed(invoice, :checkout_not_closed)
        end
    end
  end

  defp close_one(_invoice, _without_provider, _closed_reason, _completed), do: :ok

  # Paid through the session, and money recorded another way: what is still due waits
  # for the session's webhook, or an admin.
  defp paid_another_way(%Invoice{} = invoice, %{"provider_session_id" => id} = checkout) do
    with :settled <- flag_and_tell(invoice.uuid, &flag_completed(&1, [checkout])),
         do: tell_paid_twice(invoice.uuid, id)
  end

  # Nothing left due, and the page was paid through all the same: that money has no
  # invoice to go to. The webhook holds it when it comes; if it is lost, only this says so.
  defp tell_paid_twice(invoice_uuid, session_id) do
    with %Invoice{status: "paid"} = invoice <- RepoHelper.repo().get(Invoice, invoice_uuid),
         true <- session_id in completed_sessions(invoice.metadata),
         do: Notifications.payment_failed(invoice, :paid_through_page)
  end

  # The session's own payment: closed by the customer paying it, nothing to ask.
  # Its id when `data` names one of the invoice's sessions.
  defp paid_through(%Invoice{} = invoice, %{} = data) do
    case data["session_id"] || data[:session_id] do
      id when is_binary(id) ->
        if Enum.any?(records(invoice.metadata), &(&1["provider_session_id"] == id)), do: id

      _ ->
        nil
    end
  end

  defp paid_through(_invoice, _data), do: nil

  defp drop_completed_flag(invoice_uuid) do
    with %Invoice{} = invoice <- RepoHelper.repo().get(Invoice, invoice_uuid),
         %{"reason" => reason} when reason in @waiting_reasons <-
           Invoice.payment_uncertain(invoice) do
      Billing.clear_payment_uncertain(invoice)
    end
  end

  defp close_failed(%Invoice{} = invoice, provider, session_id, reason) do
    Logger.warning(
      "Invoice #{invoice.invoice_number}: its #{provider} checkout session #{session_id} " <>
        "could not be closed: #{brief(reason)}"
    )

    note_close_failed(invoice.uuid, session_id)
  end

  defp note_close_failed(invoice_uuid, session_id) do
    at = DateTime.to_iso8601(UtilsDate.utc_now())
    change_record(invoice_uuid, session_id, &Map.put(&1, "close_failed_at", at))
  end

  # `fun` over the record of `session_id`, under the invoice's row lock.
  defp change_record(invoice_uuid, session_id, fun) do
    repo = RepoHelper.repo()

    {:ok, _} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        with %Invoice{} = locked <- lock_invoice(invoice_uuid, repo),
             do: put_checkout(locked, session_id, fun)
      end)
  end

  # On the locked row: `fun` over the record of `session_id`.
  defp put_checkout(%Invoice{} = locked, session_id, fun) do
    metadata = locked.metadata || %{}

    case update_record(metadata, session_id, fun) do
      ^metadata ->
        locked

      updated ->
        locked
        |> Ecto.Changeset.change(metadata: updated)
        |> RepoHelper.repo().update!()
    end
  end

  defp lock_invoice(uuid, repo) do
    from(i in Invoice, where: i.uuid == ^uuid, lock: "FOR UPDATE")
    |> repo.one()
  end

  # Never inside a transaction (the provider is asked), and never raising: what was
  # recorded stands. Inside one, the caller's session is left as it is.
  defp outside_transaction(invoice_uuid, fun) do
    repo = RepoHelper.repo()

    with false <- repo.in_transaction?(),
         %Invoice{} = invoice <- repo.get(Invoice, invoice_uuid) do
      _ = fun.(invoice)
    end

    :ok
  catch
    kind, value ->
      Logger.error(
        "Could not close the checkout session of invoice #{invoice_uuid}: " <>
          brief(if(kind == :error, do: value, else: kind))
      )

      :ok
  end
end
