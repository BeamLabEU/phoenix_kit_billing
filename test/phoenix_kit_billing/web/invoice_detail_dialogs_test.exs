defmodule PhoenixKitBilling.Web.InvoiceDetailDialogsTest do
  @moduledoc """
  What the invoice page's Refund and Void dialogs tell the admin: the refund
  cap that applies to the chosen method, what voiding does to an open
  checkout, and error flashes in the admin's language.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice}
  alias PhoenixKitBilling.Providers.PayPal
  alias PhoenixKitBilling.Test.Repo
  alias PhoenixKitBilling.Web.InvoiceDetail.Helpers

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    Repo.delete_all(Currency)

    {:ok, _eur} =
      Billing.create_currency(%{
        code: "EUR",
        name: "Euro",
        symbol: "€",
        is_default: true,
        exchange_rate: "1.0"
      })

    user = fixture_user()

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email)), user: user}
  end

  defp sent_invoice(user, attrs \\ %{}) do
    {:ok, invoice} =
      Billing.create_invoice(
        user.uuid,
        Map.merge(%{total: Decimal.new("30.00"), currency: "EUR"}, attrs)
      )

    {:ok, sent} = invoice |> Invoice.status_changeset("sent") |> Repo.update()
    sent
  end

  defp refund_max_text(view) do
    view
    |> element("form[phx-submit=record_refund] .fieldset-label")
    |> render()
  end

  describe "refund dialog: Max" do
    # 20.00 paid by bank transfer and 10.00 through Stripe: Stripe can give
    # back at most its own 10.00, a recorded refund up to the whole 30.00.
    setup %{user: user} do
      invoice = sent_invoice(user)
      {:ok, _} = Billing.record_payment(invoice, %{amount: "20.00", payment_method: "bank"}, nil)

      {:ok, _} =
        Billing.record_payment(
          Repo.get!(Invoice, invoice.uuid),
          %{
            amount: "10.00",
            payment_method: "stripe",
            provider_transaction_id: "pi_123",
            provider_data: %{"payment_intent_id" => "pi_123"}
          },
          nil
        )

      {:ok, invoice: Repo.get!(Invoice, invoice.uuid)}
    end

    test "is the provider's refundable amount for a refund made at the provider", %{
      conn: conn,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("button[phx-click=open_refund_modal]") |> render_click()

      render_change(view, "update_refund_form", %{"payment_method" => "stripe"})
      assert refund_max_text(view) =~ "10"
      refute refund_max_text(view) =~ "30"

      # Only recording it: the cap is the paid amount again.
      render_change(view, "update_refund_form", %{
        "payment_method" => "stripe",
        "record_only" => "true"
      })

      assert refund_max_text(view) =~ "30"
    end

    test "is the paid amount for a method with no provider", %{conn: conn, invoice: invoice} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("button[phx-click=open_refund_modal]") |> render_click()

      render_change(view, "update_refund_form", %{"payment_method" => "bank"})
      assert refund_max_text(view) =~ "30"
    end

    # PayPal took no payment on this invoice, so a refund through it is only
    # recorded: the cap is the paid amount, not nothing.
    test "is the paid amount for a provider with no payment on the invoice", %{
      conn: conn,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("button[phx-click=open_refund_modal]") |> render_click()

      render_change(view, "update_refund_form", %{"payment_method" => "paypal"})
      assert refund_max_text(view) =~ "30"
      refute has_element?(view, "#refund-at-provider-note")
    end
  end

  describe "void dialog: the customer's open checkout" do
    defp with_checkout(invoice, provider) do
      metadata =
        Map.put(invoice.metadata || %{}, "checkout", %{
          "provider" => provider,
          "provider_session_id" => "cs_test_1"
        })

      invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
    end

    test "says a Stripe checkout is closed too", %{conn: conn, user: user} do
      Settings.update_setting("billing_stripe_enabled", "true")
      Settings.update_setting("billing_stripe_secret_key", "sk_test_123")

      on_exit(fn ->
        Settings.update_setting("billing_stripe_enabled", "false")
        Settings.update_setting("billing_stripe_secret_key", "")
      end)

      invoice = user |> sent_invoice() |> with_checkout("stripe")
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("#void-invoice-button") |> render_click()

      assert has_element?(view, "#void-checkout-note", "Stripe is closed too")
    end

    # PayPal is switched on and configured, but has no way to close a checkout.
    test "warns when the provider cannot close its checkout", %{conn: conn, user: user} do
      Settings.update_setting("billing_paypal_enabled", "true")
      Settings.update_setting("billing_paypal_client_id", "client_123")
      Settings.update_setting("billing_paypal_client_secret", "secret_123")

      on_exit(fn ->
        Settings.update_setting("billing_paypal_enabled", "false")
        Settings.update_setting("billing_paypal_client_id", "")
        Settings.update_setting("billing_paypal_client_secret", "")
      end)

      assert PayPal.available?()

      invoice = user |> sent_invoice() |> with_checkout("paypal")
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("#void-invoice-button") |> render_click()

      assert has_element?(view, "#void-checkout-note", "cannot be closed from here")
      refute has_element?(view, "#void-checkout-note", "closed too")
    end

    # The void leaves the session open then (`:provider_not_available`).
    test "warns when the provider that could close it is switched off", %{
      conn: conn,
      user: user
    } do
      Settings.update_setting("billing_stripe_enabled", "false")
      invoice = user |> sent_invoice() |> with_checkout("stripe")
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("#void-invoice-button") |> render_click()

      assert has_element?(view, "#void-checkout-note", "cannot be closed from here")
      refute has_element?(view, "#void-checkout-note", "closed too")
    end

    # Recording a checkout session broadcasts nothing: the page still holds
    # the invoice as it was before the customer opened the checkout.
    test "reads a checkout the customer opened after the page loaded", %{conn: conn, user: user} do
      invoice = sent_invoice(user)
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

      with_checkout(invoice, "paypal")
      view |> element("#void-invoice-button") |> render_click()

      assert has_element?(view, "#void-checkout-note", "cannot be closed from here")
    end

    # A void of an invoice holding money is refused and closes nothing.
    test "says nothing for an invoice holding money" do
      invoice = %Invoice{
        paid_amount: Decimal.new("5"),
        metadata: %{"checkout" => %{"provider" => "paypal", "provider_session_id" => "cs_1"}}
      }

      assert Helpers.void_checkout_note(invoice) == nil

      assert {:left_open, "paypal"} =
               Helpers.void_checkout_note(%{invoice | paid_amount: Decimal.new(0)})
    end

    test "promises to close a Razorpay link, not an old order session" do
      for {key, value} <- [{"enabled", "true"}, {"key_id", "x"}, {"key_secret", "x"}] do
        PhoenixKit.Settings.update_setting("billing_razorpay_#{key}", value)
      end

      on_exit(fn ->
        PhoenixKit.Settings.update_setting("billing_razorpay_enabled", "false")
      end)

      note = fn session ->
        Helpers.void_checkout_note(%Invoice{
          paid_amount: Decimal.new(0),
          metadata: %{
            "checkout" => %{"provider" => "razorpay", "provider_session_id" => session}
          }
        })
      end

      assert note.("plink_1") == {:closed, "razorpay"}
      assert note.("order_1") == {:left_open, "razorpay"}
    end

    test "says nothing without an open checkout", %{conn: conn, user: user} do
      invoice = sent_invoice(user)
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      view |> element("#void-invoice-button") |> render_click()

      refute has_element?(view, "#void-checkout-note")
    end
  end

  test "an error flash is in the admin's language", %{conn: conn, user: user} do
    invoice = sent_invoice(user)
    # The Refund button is offered only for an invoice holding money.
    {:ok, _} = Billing.record_payment(invoice, %{amount: "10.00", payment_method: "bank"}, nil)

    {:ok, view, _html} =
      conn
      |> put_test_locale("et")
      |> live("/en/admin/billing/invoices/#{invoice.uuid}")

    view |> element("button[phx-click=open_refund_modal]") |> render_click()
    render_change(view, "update_refund_form", %{"amount" => "5", "description" => ""})
    render_hook(view, "record_refund", %{})

    assert has_element?(view, "#flash-error", "Tagasimakse põhjus on kohustuslik")
  end

  describe "flashes say what happened, not the raw error term" do
    # The emails module is not a dependency here, so nothing can be sent.
    test "sending an invoice with no emails module warns that nothing was sent", %{
      conn: conn,
      user: user
    } do
      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{total: Decimal.new("30.00"), currency: "EUR"})

      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      render_hook(view, "open_send_modal", %{})
      render_hook(view, "update_send_form", %{"email" => "customer@example.com"})
      render_hook(view, "send_invoice", %{})

      assert Repo.get!(Invoice, invoice.uuid).status == "sent"
      assert has_element?(view, "#flash-warning", "Invoice saved, but no email was sent")
    end

    test "a refused receipt names the reason in words", %{conn: conn, user: user} do
      invoice = sent_invoice(user)
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      render_hook(view, "generate_receipt", %{})

      assert has_element?(
               view,
               "#flash-error",
               "Failed to generate receipt: There are no payments to process."
             )

      refute has_element?(view, "#flash-error", "no_payments")
    end
  end
end
