defmodule PhoenixKitBilling.WebhookReviewFixesTest do
  @moduledoc """
  Webhook handling: a Stripe checkout completed unpaid (a delayed payment
  method) books nothing until the async success arrives; a payment that settles
  the invoice sends the receipt; an EveryPay callback with a reference that is
  no plain token is refused before any request; and the receipt status reads
  the ledger's net amount.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, Providers, Transaction, WebhookProcessor}
  alias PhoenixKitBilling.Test.Repo
  alias PhoenixKitBilling.Web.WebhookController

  @guest %{email: "ann@example.com", name: "Ann Guest"}

  setup do
    Application.put_env(:phoenix_kit_billing, :invoice_link_secret, String.duplicate("k", 64))
    on_exit(fn -> Application.delete_env(:phoenix_kit_billing, :invoice_link_secret) end)
    :ok
  end

  defp sent_invoice! do
    {:ok, invoice} =
      Billing.create_guest_invoice(@guest, %{
        total: Decimal.new("15.00"),
        subtotal: Decimal.new("15.00"),
        currency: "EUR",
        line_items: [
          %{"name" => "Yoga class", "quantity" => 1, "unit_price" => "15.00", "total" => "15.00"}
        ]
      })

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)
    invoice
  end

  defp session_event(type, invoice, payment_status) do
    %{
      "id" => "evt_#{System.unique_integer([:positive])}",
      "type" => type,
      "data" => %{
        "object" => %{
          "id" => "cs_#{invoice.uuid}",
          "mode" => "payment",
          "payment_status" => payment_status,
          "payment_intent" => "pi_#{System.unique_integer([:positive])}",
          "amount_total" => 1500,
          "currency" => "eur",
          "customer_email" => "ann@example.com",
          "metadata" => %{"invoice_uuid" => invoice.uuid}
        }
      }
    }
  end

  defp process(payload) do
    {:ok, event} = Providers.handle_webhook_event(:stripe, payload)
    WebhookProcessor.process(event)
  end

  describe "a Stripe checkout paid by a delayed method" do
    test "completing unpaid books nothing; the async success books the payment" do
      invoice = sent_invoice!()

      assert {:ok, :awaiting_payment} =
               process(session_event("checkout.session.completed", invoice, "unpaid"))

      assert Billing.get_invoice!(invoice.uuid).status == "sent"

      assert {:ok, %Invoice{status: "paid"}} =
               process(session_event("checkout.session.async_payment_succeeded", invoice, "paid"))
    end

    test "the async failure books nothing and closes the session" do
      invoice = sent_invoice!()
      %{"data" => %{"object" => %{"id" => session_id}}} = session_event("x", invoice, "unpaid")

      invoice
      |> Ecto.Changeset.change(
        metadata: %{"checkout" => %{"provider" => "stripe", "provider_session_id" => session_id}}
      )
      |> Repo.update!()

      process(session_event("checkout.session.completed", invoice, "unpaid"))

      assert {:ok, _} =
               process(session_event("checkout.session.async_payment_failed", invoice, "unpaid"))

      stored = Billing.get_invoice!(invoice.uuid)
      assert stored.status == "sent"

      # The dead session is not offered again, and does not block a void.
      assert Billing.open_checkout(stored.metadata) == nil
      assert {:ok, %Invoice{status: "void"}} = Billing.void_invoice(stored, "Not paid")
    end
  end

  test "a payment that settles the invoice sends the receipt" do
    invoice = sent_invoice!()

    assert {:ok, %Invoice{status: "paid"}} =
             process(session_event("checkout.session.completed", invoice, "paid"))

    paid = Billing.get_invoice!(invoice.uuid)
    assert paid.receipt_number
    assert [%{"email" => "ann@example.com"}] = paid.receipt_data["send_history"]
  end

  test "an EveryPay reference that is no plain token is refused" do
    conn =
      WebhookController.everypay(Phoenix.ConnTest.build_conn(:post, "/"), %{
        "payment_reference" => "../../other/path?x=1&"
      })

    assert conn.status == 400
    assert JSON.decode!(conn.resp_body) == %{"error" => "Invalid payment_reference"}
  end

  describe "calculate_receipt_status/2" do
    defp tx(amount), do: %Transaction{amount: Decimal.new(amount)}

    test "a refund of part of what was paid leaves it paid" do
      invoice = %Invoice{
        status: "paid",
        total: Decimal.new("100"),
        paid_amount: Decimal.new("40")
      }

      assert Billing.calculate_receipt_status(invoice, [tx("100"), tx("-60")]) == "paid"
    end

    test "a refund of all of it is refunded" do
      invoice = %Invoice{status: "void", total: Decimal.new("100"), paid_amount: Decimal.new("0")}

      assert Billing.calculate_receipt_status(invoice, [tx("100"), tx("-100")]) == "refunded"
    end
  end
end
