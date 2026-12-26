defmodule PhoenixKitBilling.DashboardRevenueTest do
  @moduledoc """
  The dashboard's revenue tiles summed `total` across currencies and showed it in
  the base currency: a USD 100 and a EUR 100 invoice read "200 EUR", and a half-paid
  sent invoice counted its whole total as pending. Revenue is per currency now,
  paid from `paid_amount`, pending from what is still owed.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice}

  setup do
    Repo.delete_all(Invoice)
    Repo.delete_all(Currency)

    for {code, default?} <- [{"EUR", true}, {"USD", false}] do
      {:ok, _} =
        Billing.create_currency(%{
          code: code,
          name: code,
          symbol: code,
          is_default: default?,
          exchange_rate: "1.0"
        })
    end

    %{user: fixture_user()}
  end

  defp invoice!(user, currency, status, total, paid) do
    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{total: Decimal.new(total), currency: currency})

    Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
      set: [status: status, paid_amount: Decimal.new(paid)]
    )
  end

  test "figures are per currency, never added across them", %{user: user} do
    invoice!(user, "EUR", "paid", "100.00", "100.00")
    invoice!(user, "USD", "paid", "100.00", "100.00")

    stats = Billing.get_dashboard_stats()

    assert Decimal.equal?(stats.total_paid_revenue, "100.00")
    assert [{"EUR", eur}, {"USD", usd}] = stats.paid_revenue_by_currency
    assert Decimal.equal?(eur, "100.00")
    assert Decimal.equal?(usd, "100.00")
  end

  test "pending counts what is still owed, paid counts money received", %{user: user} do
    invoice!(user, "EUR", "sent", "100.00", "60.00")
    invoice!(user, "EUR", "paid", "50.00", "45.00")

    stats = Billing.get_dashboard_stats()

    assert Decimal.equal?(stats.pending_revenue, "40.00")
    assert Decimal.equal?(stats.total_paid_revenue, "45.00")
  end
end
