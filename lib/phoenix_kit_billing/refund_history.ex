defmodule PhoenixKitBilling.RefundHistory do
  @moduledoc false
  # What an invoice knows of its refunds, for `ProviderRefunds` to decide whether a
  # request has been made before: its refund rows, and the refunds an admin dealt
  # with that are on no row (`metadata["refunds_dismissed"]`). The same list keeps a
  # refund a repeat was answered with when the ledger already counted it, so that its
  # key is found; such an entry names no provider when a row has the refund's id.
  #
  # That list also keeps the callers' keys of requests an admin called "not made"
  # (`"not_made" => true`). Those are not refunds: only the lookup by key reads them.

  import Ecto.Query

  alias PhoenixKit.RepoHelper
  alias PhoenixKitBilling.{Invoice, Transaction}

  # The refund rows of an invoice, oldest first.
  def rows(invoice_uuid) do
    RepoHelper.repo().all(
      from(t in Transaction,
        where: t.invoice_uuid == ^invoice_uuid and t.amount < 0,
        order_by: [asc: t.inserted_at, asc: t.uuid],
        select: %{
          uuid: t.uuid,
          amount: t.amount,
          provider_transaction_id: t.provider_transaction_id,
          payment_method: t.payment_method,
          provider_data: t.provider_data,
          inserted_at: t.inserted_at
        }
      )
    )
  end

  @doc false
  # One record per refund: `id` (what a confirmation names), the request's `key`,
  # the payment, the row's `amount`, the `part` sent and the whole `requested`.
  def records(%Invoice{} = invoice) do
    Enum.map(rows(invoice.uuid), &from_row/1) ++ Enum.map(dismissed(invoice), &from_dismissed/1)
  end

  defp from_row(row) do
    data = row.provider_data || %{}

    %{
      id: row.uuid,
      key: data["request_key"],
      payment_uuid: data["part_payment_uuid"] || data["refunded_transaction_uuid"],
      amount: Decimal.abs(row.amount),
      part: decimal(data["part_amount"]),
      requested: decimal(data["requested_amount"]),
      refund_id: row.provider_transaction_id,
      status: data["refund_status"],
      reversed?: is_binary(data["reversed_by_uuid"]),
      at: row.inserted_at
    }
  end

  defp from_dismissed(entry) do
    part = decimal(entry["amount"])

    %{
      id: entry["id"],
      key: entry["request_key"],
      payment_uuid: entry["payment_uuid"],
      amount: part,
      part: part,
      requested: decimal(entry["requested"]),
      refund_id: nil,
      status: nil,
      reversed?: false,
      at: time(entry["at"])
    }
  end

  @doc false
  # The refunds an admin dealt with.
  def dismissed(%Invoice{} = invoice), do: Enum.reject(entries(invoice), & &1["not_made"])

  @doc false
  # Everything the list holds.
  def entries(%Invoice{metadata: metadata}), do: (metadata || %{})["refunds_dismissed"] || []

  @doc false
  # The list, once the unresolved refund `pending` of a caller's key has been called
  # not made: the key, and the refunds that were known then.
  def with_not_made(%Invoice{} = invoice, pending) do
    key = pending["request_key"]

    entry = %{
      "id" => Ecto.UUID.generate(),
      "not_made" => true,
      "request_key" => key,
      "seen" => pending["rows_before"] ++ Enum.map(dismissed(invoice), & &1["id"]),
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    Enum.reject(entries(invoice), &(&1["not_made"] && &1["request_key"] == key)) ++ [entry]
  end

  @doc false
  # The refunds that were known when the request under `key` was called not made,
  # or nil when it never was.
  def seen_when_not_made(%Invoice{} = invoice, key) do
    Enum.find_value(entries(invoice), fn entry ->
      if entry["not_made"] && entry["request_key"] == key, do: entry["seen"]
    end)
  end

  @doc false
  # What is kept of the unresolved refund `pending` an admin dealt with.
  def dismissed_entry(pending) do
    pending
    |> Map.take(~w(request_key key_source payment_uuid provider amount requested))
    |> Map.merge(%{"id" => Ecto.UUID.generate(), "at" => DateTime.to_iso8601(DateTime.utc_now())})
  end

  @doc false
  # What the ledger row that settles `pending` keeps of the request.
  def stamp(pending) do
    %{
      "request_key" => pending["request_key"],
      "key_source" => pending["key_source"],
      "requested_amount" => pending["requested"],
      "part_amount" => pending["amount"],
      "part_payment_uuid" => pending["payment_uuid"]
    }
    |> Map.reject(fn {_name, value} -> is_nil(value) end)
  end

  @doc false
  def by_key(records, key), do: Enum.filter(records, &(&1.key == key))

  @doc false
  # The refunds that gave back `amount`, as a row, a part or a whole request.
  def equal_to(records, %Decimal{} = amount) do
    Enum.filter(records, fn record ->
      not record.reversed? and
        Enum.any?([record.amount, record.part, record.requested], &equal?(&1, amount))
    end)
  end

  @doc false
  # What the parts sent under one request's key add up to. A part booked by two rows
  # (the webhook's and ours) counts once.
  def parts_total(records) do
    records
    |> Enum.uniq_by(& &1.payment_uuid)
    |> Enum.reduce(Decimal.new(0), &Decimal.add(&2, &1.part || &1.amount))
  end

  defp equal?(nil, _amount), do: false
  defp equal?(value, amount), do: Decimal.equal?(value, amount)

  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(_value), do: nil

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> time
      _ -> nil
    end
  end

  defp time(_value), do: nil
end
