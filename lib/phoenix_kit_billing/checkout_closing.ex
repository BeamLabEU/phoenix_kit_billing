defmodule PhoenixKitBilling.CheckoutClosing do
  @moduledoc false
  # An open hosted checkout takes the money for its invoice for as long as it lives,
  # whatever else happened to the invoice meanwhile. This closes it: before a charge
  # (`before_charge/1`), after a payment is recorded (`after_payment/2`) and after a
  # payment is held or a charge is in doubt (`after_hold/2`).
  #
  # The provider is asked outside any transaction, and what came of it is written to
  # `metadata["checkout"]` under the invoice's row lock. After a record was made,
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

  # What `put_payment_uncertain/3` stores for a session the customer paid through.
  @completed_reason inspect(:checkout_completed)

  @typedoc """
  What closing a session came to: `:closed` (it can no longer be paid),
  `:not_supported` (the provider cannot close its sessions), `:unavailable` (the
  provider is not configured any more), `:completed` (the customer paid through it
  already) or `{:error, reason}` (not known: it may still be open).
  """
  @type outcome ::
          :closed | :not_supported | :unavailable | :completed | {:error, term()}

  @doc "Closes a session at its provider."
  @spec expire(String.t() | atom(), String.t()) :: outcome()
  def expire(provider, session_id) do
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
  Closes the invoice's open session before the invoice is charged another way.

  `{:ok, session_id}` (or `{:ok, nil}` with none) says the charge may go on;
  `{:completed, checkout}` that the customer has paid through the session, and the
  charge must not; `{:error, :checkout_open}` that the provider could not say, so
  not this time.
  """
  @spec before_charge(Invoice.t()) ::
          {:ok, String.t() | nil} | {:completed, map()} | {:error, :checkout_open}
  def before_charge(%Invoice{} = invoice) do
    case Billing.open_checkout(invoice.metadata || %{}) do
      %{"provider" => provider, "provider_session_id" => id} = checkout ->
        case expire(provider, id) do
          :closed ->
            Billing.mark_checkout_session_closed(invoice.uuid, id, "charge")
            {:ok, id}

          :not_supported ->
            {:ok, id}

          :unavailable ->
            warn_left_open(invoice, provider)
            {:ok, id}

          :completed ->
            {:completed, checkout}

          {:error, reason} ->
            close_failed(invoice, provider, id, reason)
            {:error, :checkout_open}
        end

      # Written by hand, without a provider: nothing to ask.
      %{"provider_session_id" => id} ->
        {:ok, id}

      nil ->
        {:ok, nil}
    end
  end

  @doc """
  After money was recorded on the invoice: its open session would take it again, or
  asks for an amount that is no longer due. `booked` is the ledger row, which may be
  the session's own payment.
  """
  @spec after_payment(String.t(), struct() | nil) :: :ok
  def after_payment(invoice_uuid, booked \\ nil) do
    outside_transaction(invoice_uuid, fn invoice ->
      checkout = (invoice.metadata || %{})["checkout"]

      if paid_through?(checkout, booked && booked.provider_data) do
        Billing.mark_checkout_session_closed(
          invoice.uuid,
          checkout["provider_session_id"],
          "paid"
        )

        drop_completed_flag(invoice.uuid)
      else
        close(invoice, "payment_received", &paid_another_way/2)
        if invoice.status == "paid", do: drop_completed_flag(invoice.uuid)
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
      checkout = (invoice.metadata || %{})["checkout"]

      if paid_through?(checkout, charge) do
        Billing.mark_checkout_session_closed(
          invoice.uuid,
          checkout["provider_session_id"],
          "paid"
        )

        # The session's money is here: what is held says so, not the wait for it.
        drop_completed_flag(invoice.uuid)
      else
        close(invoice, "payment_held", fn _invoice, _checkout -> :ok end)
      end
    end)
  end

  @doc """
  On the invoice under its row lock: the customer paid through `checkout`, and the
  webhook has not said so yet. The session takes no more money, so it is marked
  closed; an invoice with something still due is flagged as a charge that may have
  gone through, which nothing charges or offers to pay until the webhook books the
  payment or an admin checked the provider. `{:flagged, invoice}` or `:settled`
  (nothing left due).
  """
  @spec flag_completed(Invoice.t(), map()) :: {:flagged, Invoice.t()} | :settled
  def flag_completed(%Invoice{} = locked, %{"provider_session_id" => id} = checkout) do
    locked = put_checkout(locked, id, &closed(&1, "completed"))

    cond do
      not Invoice.payable?(locked) or not Decimal.positive?(Invoice.remaining_amount(locked)) ->
        :settled

      Invoice.payment_uncertain(locked) != nil ->
        {:flagged, locked}

      true ->
        {:ok, flagged} =
          Billing.put_payment_uncertain(locked, checkout["provider"], :checkout_completed)

        {:flagged, flagged}
    end
  end

  @doc """
  The provider says the payment of a session the customer completed failed: nothing
  was taken, so the invoice waiting on it can be charged or paid again.
  """
  @spec payment_failed(String.t(), String.t()) :: :ok
  def payment_failed(invoice_uuid, session_id) do
    outside_transaction(invoice_uuid, fn invoice ->
      checkout = (invoice.metadata || %{})["checkout"]

      with %{"provider_session_id" => ^session_id, "closed_reason" => "completed"} <- checkout,
           %{"reason" => @completed_reason} <- Invoice.payment_uncertain(invoice) do
        Billing.confirm_no_payment_taken(invoice)
      end
    end)
  end

  # ============================================

  defp close(%Invoice{} = invoice, closed_reason, completed) do
    case Billing.open_checkout(invoice.metadata || %{}) do
      %{"provider" => provider, "provider_session_id" => id} = checkout ->
        case expire(provider, id) do
          :closed ->
            Billing.mark_checkout_session_closed(invoice.uuid, id, closed_reason)

          :not_supported ->
            :ok

          :unavailable ->
            warn_left_open(invoice, provider)

          :completed ->
            completed.(invoice, checkout)

          {:error, reason} ->
            close_failed(invoice, provider, id, reason)
            Notifications.payment_failed(invoice, :checkout_not_closed)
        end

      _none ->
        :ok
    end
  end

  # Paid through the session, and money recorded another way: what is still due waits
  # for the session's webhook, or an admin.
  defp paid_another_way(%Invoice{} = invoice, checkout) do
    repo = RepoHelper.repo()

    {:ok, result} =
      repo.transaction(fn ->
        LockWait.limit(repo)

        case lock_invoice(invoice.uuid, repo) do
          nil -> :settled
          locked -> flag_completed(locked, checkout)
        end
      end)

    case result do
      {:flagged, flagged} -> Notifications.payment_failed(flagged, :payment_uncertain)
      :settled -> :ok
    end
  end

  # The session's own payment: closed by the customer paying it, nothing to ask.
  defp paid_through?(%{"provider_session_id" => id}, %{} = data) when is_binary(id),
    do: (data["session_id"] || data[:session_id]) == id

  defp paid_through?(_checkout, _data), do: false

  defp drop_completed_flag(invoice_uuid) do
    with %Invoice{} = invoice <- RepoHelper.repo().get(Invoice, invoice_uuid),
         %{"reason" => @completed_reason} <- Invoice.payment_uncertain(invoice) do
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

  # On the locked row: `fun` over the recorded session, when it is still `session_id`.
  defp put_checkout(%Invoice{} = locked, session_id, fun) do
    case locked.metadata do
      %{"checkout" => %{"provider_session_id" => ^session_id} = checkout} = metadata ->
        locked
        |> Ecto.Changeset.change(metadata: Map.put(metadata, "checkout", fun.(checkout)))
        |> RepoHelper.repo().update!()

      _another ->
        locked
    end
  end

  defp closed(%{"closed_at" => at} = checkout, _reason) when is_binary(at), do: checkout

  defp closed(checkout, reason) do
    Map.merge(checkout, %{
      "closed_at" => DateTime.to_iso8601(UtilsDate.utc_now()),
      "closed_reason" => reason
    })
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
