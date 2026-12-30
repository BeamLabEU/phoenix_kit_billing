defmodule PhoenixKitBilling.CheckoutClosing do
  @moduledoc false
  # An open hosted checkout takes the money for its invoice for as long as it lives,
  # whatever else happened to the invoice meanwhile. This closes it: before a charge
  # (`before_charge/1`), after a payment is recorded (`after_payment/2`) and after a
  # payment is held or a charge is in doubt (`after_hold/2`).
  #
  # `metadata["checkout"]` is the session handed out last; `["checkout"]["earlier"]`
  # keeps the ones it replaced that could not be closed. Every record without
  # `"closed_at"` is asked about, past its expiry too: a session paid before it
  # expired looks expired here while its webhook is still on the way.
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

  @typedoc """
  What closing a session came to: `:closed` (it can no longer be paid),
  `:not_supported` (the provider cannot close its sessions), `:unavailable` (the
  provider is not configured any more), `:completed` (the customer paid through it
  already) or `{:error, reason}` (not known: it may still be open, or be paid).
  """
  @type outcome ::
          :closed | :not_supported | :unavailable | :completed | {:error, term()}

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

  @doc """
  Closes a session at its provider. One the provider does not know counts as closed.
  """
  @spec expire(String.t() | atom(), String.t()) :: outcome()
  def expire(provider, session_id) do
    case close_at_provider(provider, session_id) do
      {:error, :checkout_not_found} -> :closed
      outcome -> outcome
    end
  end

  # For a recorded session: one the provider does not know (its keys or account were
  # changed) is not taken for unpaid while a payment through it may still be reported.
  defp ask(%{"provider" => provider, "provider_session_id" => id} = record) do
    case close_at_provider(provider, id) do
      {:error, :checkout_not_found} = gone ->
        if awaited?(record), do: gone, else: :closed

      outcome ->
        outcome
    end
  end

  # Written by hand, without a provider: nothing to ask.
  defp ask(_record), do: :not_supported

  defp close_at_provider(provider, session_id) do
    case Providers.expire_checkout_session(provider, session_id) do
      :ok ->
        :closed

      {:error, :not_supported} ->
        :not_supported

      {:error, reason} when reason in [:provider_not_available, :provider_not_found] ->
        :unavailable

      {:error, :checkout_completed} ->
        :completed

      {:error, reason} ->
        {:error, reason}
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
    asked =
      Enum.map(unclosed(invoice.metadata), fn record ->
        {record, ask_before_charge(invoice, record)}
      end)

    of = fn answer -> for {record, ^answer} <- asked, do: record end

    cond do
      (completed = of.(:completed)) != [] -> {:completed, completed}
      (unanswered = of.(:unanswered)) != [] -> {:unanswered, unanswered}
      of.(:open) != [] -> {:error, :checkout_open}
      true -> {:ok, Enum.map(asked, fn {record, _} -> record["provider_session_id"] end)}
    end
  end

  defp ask_before_charge(invoice, record) do
    %{"provider_session_id" => id} = record

    case ask(record) do
      :closed ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, "charge")
        :ok

      :not_supported ->
        :ok

      :unavailable ->
        warn_left_open(invoice, record["provider"])
        :ok

      :completed ->
        :completed

      {:error, reason} ->
        close_failed(invoice, record["provider"], id, reason)
        if awaited?(record), do: :open, else: :unanswered
    end
  end

  @doc """
  Before a new session is made for the invoice: the recorded ones are closed, and one
  the customer has paid through stops the new one (`{:error, :payment_under_review}`,
  the invoice flagged). `{:ok, asked}` holds the answer for each session asked about
  (id => outcome), so that `after_new_session/3` does not ask them again.
  """
  @spec before_new_session(Invoice.t()) ::
          {:ok, %{String.t() => term()}} | {:error, :payment_under_review}
  def before_new_session(%Invoice{} = invoice) do
    if RepoHelper.repo().in_transaction?() do
      {:ok, %{}}
    else
      answered = Enum.map(unclosed(invoice.metadata), &{&1, ask_to_replace(invoice, &1)})

      case for({record, :completed} <- answered, do: record) do
        [] ->
          {:ok,
           Map.new(answered, fn {record, answer} -> {record["provider_session_id"], answer} end)}

        completed ->
          paid_before_replaced(invoice.uuid, completed)
      end
    end
  end

  @doc """
  After `new_id` was recorded: the sessions it replaced are closed (`asked` were tried
  just before, `before_new_session/1`). One paid through meanwhile takes the new one back:
  `{:error, :payment_under_review}`. One that cannot be closed stays on record.
  """
  @spec after_new_session(Invoice.t(), String.t(), %{String.t() => term()}) ::
          :ok | {:error, :payment_under_review}
  def after_new_session(%Invoice{uuid: uuid}, new_id, asked) do
    repo = RepoHelper.repo()

    with false <- repo.in_transaction?(),
         %Invoice{} = invoice <- repo.get(Invoice, uuid) do
      {new, replaced} =
        invoice.metadata
        |> unclosed()
        |> Enum.split_with(&(&1["provider_session_id"] == new_id))

      answered =
        Enum.map(replaced, fn %{"provider_session_id" => id} = record ->
          {record, Map.get_lazy(asked, id, fn -> ask_to_replace(invoice, record) end)}
        end)

      # A provider that cannot close its sessions: superseded, left to expire. Only
      # now that the new one is there.
      for {%{"provider_session_id" => id}, :not_supported} <- answered,
          do: Billing.mark_checkout_session_closed(uuid, id, "replaced")

      case for({record, :completed} <- answered, do: record) do
        [] ->
          :ok

        completed ->
          Enum.each(new, &ask_to_replace(invoice, &1))
          paid_before_replaced(uuid, completed)
      end
    else
      _ -> :ok
    end
  end

  defp ask_to_replace(invoice, record) do
    %{"provider_session_id" => id} = record

    case ask(record) do
      :closed ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, "replaced")

      {:error, reason} ->
        close_failed(invoice, record["provider"], id, reason)

      left ->
        left
    end
  end

  defp paid_before_replaced(uuid, completed) do
    repo = RepoHelper.repo()

    {:ok, result} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        case lock_invoice(uuid, repo) do
          nil -> :settled
          locked -> flag_completed(locked, completed)
        end
      end)

    with {:flagged, flagged} <- result,
         do: Notifications.payment_failed(flagged, :payment_uncertain)

    {:error, :payment_under_review}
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
    do: flag(locked, records, "completed", :checkout_completed)

  @doc """
  As `flag_completed/2`, for sessions the provider could not be asked about in the
  three days past their expiry: they may have been paid, and only an admin can say.
  """
  @spec flag_unanswered(Invoice.t(), [map()]) :: {:flagged, Invoice.t()} | :settled
  def flag_unanswered(%Invoice{} = locked, records),
    do: flag(locked, records, "unanswered", :checkout_unanswered)

  defp flag(%Invoice{} = locked, records, closed_reason, reason) do
    locked =
      Enum.reduce(records, locked, fn %{"provider_session_id" => id}, invoice ->
        put_checkout(invoice, id, &closed(&1, closed_reason))
      end)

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
        Billing.confirm_no_payment_taken(invoice)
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
             %{"closed_reason" => reason} when reason in @unsettled <-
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

    case ask(record) do
      :closed ->
        Billing.mark_checkout_session_closed(invoice.uuid, id, closed_reason)

      :not_supported ->
        :ok

      :unavailable ->
        warn_left_open(invoice, provider)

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
  defp paid_another_way(%Invoice{} = invoice, checkout) do
    repo = RepoHelper.repo()

    {:ok, result} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        case lock_invoice(invoice.uuid, repo) do
          nil -> :settled
          locked -> flag_completed(locked, [checkout])
        end
      end)

    case result do
      {:flagged, flagged} -> Notifications.payment_failed(flagged, :payment_uncertain)
      :settled -> :ok
    end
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

    repo = RepoHelper.repo()

    {:ok, _} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        with %Invoice{} = locked <- lock_invoice(invoice.uuid, repo) do
          put_checkout(
            locked,
            session_id,
            &Map.put(&1, "close_failed_at", DateTime.to_iso8601(UtilsDate.utc_now()))
          )
        end
      end)
  end

  defp warn_left_open(%Invoice{} = invoice, provider) do
    Logger.warning(
      "Invoice #{invoice.invoice_number}: its #{provider} checkout session is left open, " <>
        "as the provider is not available to close it"
    )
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
