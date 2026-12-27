defmodule PhoenixKitBilling.Regression.CustomerEmailLinksTest do
  @moduledoc """
  The invoice page's send actions used to put admin print pages
  (`/admin/billing/invoices/:id/print`, `/receipt`, the credit note and payment
  confirmation pages) into customers' emails, where every link hit the admin gate.
  Receipts, credit notes and confirmations have no public page yet, so their emails
  carry no link; invoices link to the signed payment page (see guest_invoices_test).
  """

  use ExUnit.Case, async: true

  @actions "lib/phoenix_kit_billing/web/invoice_detail/actions.ex"

  test "no customer email is given an admin page's URL" do
    source = File.read!(@actions)

    for helper <- ~w(invoice_print receipt_print credit_note payment_confirmation) do
      refute source =~ "Paths.#{helper}(",
             "#{@actions} builds a customer link with Paths.#{helper}/1, an admin page"
    end
  end
end
