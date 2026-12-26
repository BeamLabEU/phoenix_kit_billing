defmodule PhoenixKitBilling.MarkOverdueTest do
  @moduledoc """
  Nothing called `mark_overdue_invoices/0`, so no invoice ever became `overdue`
  although the status flow, the dashboard and dunning all speak of it. The daily
  renewal run marks them now, trashed invoices aside.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Invoice
  alias PhoenixKitBilling.Workers.SubscriptionRenewalWorker

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_enabled", "true")
    on_exit(fn -> Settings.update_setting("billing_enabled", "false") end)
    %{user: fixture_user()}
  end

  defp sent!(user, due_date, extra \\ []) do
    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{total: Decimal.new("10.00"), currency: "EUR"})

    Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
      set: [status: "sent", due_date: due_date] ++ extra
    )

    invoice
  end

  defp status(invoice), do: Repo.get!(Invoice, invoice.uuid).status

  test "the daily run marks sent invoices past their due date overdue", %{user: user} do
    late = sent!(user, Date.add(Date.utc_today(), -1))
    not_yet = sent!(user, Date.utc_today())

    assert :ok = SubscriptionRenewalWorker.perform(%Oban.Job{args: %{}})

    assert status(late) == "overdue"
    assert status(not_yet) == "sent"
  end

  test "a trashed invoice is left as it is", %{user: user} do
    trashed = sent!(user, Date.add(Date.utc_today(), -5), trashed_at: ~U[2026-01-01 00:00:00Z])

    assert {:ok, 0} = Billing.mark_overdue_invoices()
    assert status(trashed) == "sent"
  end
end
