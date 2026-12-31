defmodule PhoenixKitBilling.Web.PaymentReviewPagesTest do
  @moduledoc """
  What the people involved see of a held payment and of a charge that may have gone
  through: the customer's pay page takes no payment, the admin pages say what to do
  and take the admin's word that the provider took nothing; and the Resume button
  of a subscription paused past its period says what the customer will be charged.
  """

  use PhoenixKitBilling.LiveCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import PhoenixKitBilling.ActivityLogAssertions

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{CheckoutClosing, Invoice, InvoiceLinks, Subscription}
  alias PhoenixKitBilling.Providers.Types.CheckoutSession
  alias PhoenixKitBilling.Test.Repo
  alias PhoenixKitBilling.Workers.SubscriptionDunningWorker

  setup %{conn: conn} do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Application.put_env(:phoenix_kit_billing, :invoice_link_secret, String.duplicate("k", 64))

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :invoice_link_secret)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_everypay_enabled", "false")
      Settings.delete_setting("billing_everypay_account_currency")
    end)

    user = fixture_user()
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))
    {:ok, conn: conn, user: user}
  end

  defp sent_invoice!(user, currency \\ "EUR") do
    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{total: Decimal.new("100.00"), currency: currency})

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)
    invoice
  end

  defp hold!(invoice) do
    {:ok, held} =
      Billing.record_unbooked_payment(
        invoice,
        %{
          provider: "everypay",
          charge_id: "ep_held",
          amount: Decimal.new("100.00"),
          currency: "USD",
          event_id: "evt_held"
        },
        "currency_mismatch"
      )

    held
  end

  defp flag!(invoice) do
    {:ok, flagged} = Billing.put_payment_uncertain(invoice, "everypay", :timeout)
    flagged
  end

  # The provider said the customer paid through the page; nothing was charged.
  defp completed!(invoice) do
    :ok =
      Billing.record_checkout_session(invoice, :stripe, %CheckoutSession{
        id: "cs_paid_page",
        url: "https://checkout.test/cs_paid_page",
        provider: :stripe,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

    stored = Billing.get_invoice!(invoice.uuid)

    {:ok, flagged} =
      CheckoutClosing.flag_completed(stored, CheckoutClosing.unclosed(stored.metadata))
      |> then(fn {:flagged, flagged} -> {:ok, flagged} end)

    flagged
  end

  defp refute_charge_wording(warning) do
    assert warning =~ "paid through the payment page"
    assert warning =~ "cs_paid_page"
    refute warning =~ "The last charge attempt may have gone through"
  end

  describe "the customer's pay page" do
    test "while a payment is held, says so and offers no payment; once dealt with, it does",
         %{conn: conn, user: user} do
      invoice = user |> sent_invoice!() |> hold!()
      path = "/billing/pay/" <> InvoiceLinks.token(invoice)

      {:ok, view, html} = live(conn, path)
      assert has_element?(view, "#billing-guest-invoice-under-review")
      assert html =~ "please do not pay it again"
      refute has_element?(view, "button[phx-click=pay]")

      {:ok, _} = Billing.resolve_unbooked_payment(invoice, 0)
      {:ok, view, _html} = live(conn, path)
      refute has_element?(view, "#billing-guest-invoice-under-review")
      assert has_element?(view, "button[phx-click=pay]")
    end

    test "while a charge may have gone through, offers no payment", %{conn: conn, user: user} do
      invoice = user |> sent_invoice!() |> flag!()

      {:ok, view, _html} = live(conn, "/billing/pay/" <> InvoiceLinks.token(invoice))
      assert has_element?(view, "#billing-guest-invoice-under-review")
      refute has_element?(view, "button[phx-click=pay]")
    end

    test "offers no EveryPay button for an invoice in another currency than its account's",
         %{conn: conn, user: user} do
      for {key, value} <- [
            {"billing_everypay_enabled", "true"},
            {"billing_everypay_api_username", "u"},
            {"billing_everypay_api_secret", "s"},
            {"billing_everypay_account_name", "EUR3D1"},
            {"billing_everypay_account_currency", "EUR"}
          ],
          do: Settings.update_setting(key, value)

      usd = sent_invoice!(user, "USD")
      {:ok, view, _html} = live(conn, "/billing/pay/" <> InvoiceLinks.token(usd))
      refute has_element?(view, "button[phx-value-provider=everypay]")
      assert has_element?(view, "button[phx-value-provider=stripe]")

      eur = sent_invoice!(user)
      {:ok, view, _html} = live(conn, "/billing/pay/" <> InvoiceLinks.token(eur))
      assert has_element?(view, "button[phx-value-provider=everypay]")
    end
  end

  describe "the admin invoice page" do
    test "does not take the admin's word while the page is open and the provider silent",
         %{conn: conn, user: user} do
      invoice = sent_invoice!(user)

      :ok =
        Billing.record_checkout_session(invoice, :stripe, %CheckoutSession{
          id: "cs_live",
          url: "https://checkout.test/cs_live",
          provider: :stripe,
          expires_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      stored = Billing.get_invoice!(invoice.uuid)
      {:ok, _} = Billing.put_payment_uncertain(stored, "stripe", :checkout_unanswered)

      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

      html =
        view |> form("#invoice-confirm-no-payment", %{"checked" => "true"}) |> render_submit()

      assert html =~ "The payment page is still open until"
      assert Invoice.payment_uncertain(Billing.get_invoice!(invoice.uuid))
    end

    test "names the payment page and its session when the customer paid through it",
         %{conn: conn, user: user} do
      invoice = user |> sent_invoice!() |> completed!()

      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

      view |> element("#invoice-payment-uncertain") |> render() |> refute_charge_wording()
    end

    test "says when a checkout could not be asked about in time", %{conn: conn, user: user} do
      invoice = sent_invoice!(user)
      {:ok, _} = Billing.put_payment_uncertain(invoice, "stripe", :checkout_unanswered)

      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

      assert view |> element("#invoice-payment-uncertain") |> render() =~
               "could not be asked in time"
    end

    test "lists a held payment, hides the pay buttons, and marks it dealt with",
         %{conn: conn, user: user} do
      invoice = user |> sent_invoice!() |> hold!()

      {:ok, view, html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      assert html =~ "Payment in USD held for review"
      refute has_element?(view, "button[phx-click=pay_with_provider]")

      held = view |> element("#invoice-unbooked-payment-0") |> render()
      assert held =~ "EveryPay"
      refute held =~ "everypay ep_held"

      view
      |> element("#invoice-unbooked-payment-0 button[phx-click=resolve_unbooked_payment]")
      |> render_click()

      assert [%{"resolved_at" => at}] =
               Invoice.unbooked_payments(Billing.get_invoice!(invoice.uuid))

      assert is_binary(at)
      assert has_element?(view, "button[phx-click=pay_with_provider]")
    end

    test "clears a charge that may have gone through only with the box ticked",
         %{conn: conn, user: user} do
      invoice = user |> sent_invoice!() |> flag!()

      {:ok, view, html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      assert html =~ "may have gone through at"

      html = render_submit(view, "confirm_no_payment", %{})
      assert html =~ "Tick the box"
      assert Invoice.payment_uncertain(Billing.get_invoice!(invoice.uuid))

      view |> form("#invoice-confirm-no-payment", %{"checked" => "true"}) |> render_submit()
      assert Invoice.payment_uncertain(Billing.get_invoice!(invoice.uuid)) == nil
      refute has_element?(view, "#invoice-payment-uncertain")
    end

    test "names a charge that could not be recorded, and warns before a re-charge",
         %{conn: conn, user: user} do
      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: UUIDv7.generate(),
          total: Decimal.new("100.00"),
          currency: "EUR",
          status: "sent"
        })

      {:ok, held} =
        Billing.record_unbooked_payment(
          invoice,
          %{
            provider: "stripe",
            charge_id: "ch_1",
            amount: Decimal.new("100.00"),
            currency: "EUR"
          },
          "not_recorded"
        )

      {:ok, view, html} = live(conn, "/en/admin/billing/invoices/#{held.uuid}")
      assert html =~ "taken but could not be recorded"

      button =
        view
        |> element("#invoice-unbooked-payment-0 button[phx-click=resolve_unbooked_payment]")
        |> render()

      assert button =~ "cancel the subscription first"
    end
  end

  describe "the admin subscription page" do
    defp subscription!(user, attrs) do
      {:ok, type} =
        Billing.create_subscription_type(%{
          name: "Plan",
          slug: "plan-#{System.unique_integer([:positive])}",
          price: Decimal.new("5.00"),
          currency: "EUR"
        })

      {:ok, subscription} =
        Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid, trial_days: 3})

      subscription |> Ecto.Changeset.change(attrs) |> Repo.update!()
    end

    test "says when a checkout could not be asked about in time", %{conn: conn, user: user} do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      subscription = subscription!(user, %{status: "past_due", current_period_end: ends})

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      {:ok, _} = Billing.put_payment_uncertain(invoice, "stripe", :checkout_unanswered)

      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")
      warning = view |> element("#subscription-payment-uncertain") |> render()

      assert warning =~ "could not be asked in time"
      refute warning =~ "The last charge attempt may have gone through"
    end

    test "names the payment page and its session when the customer paid through it",
         %{conn: conn, user: user} do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      subscription = subscription!(user, %{status: "past_due", current_period_end: ends})

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      completed!(invoice)

      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

      view |> element("#subscription-payment-uncertain") |> render() |> refute_charge_wording()
    end

    test "a charge that may have gone through: dunning restarts once the admin checked",
         %{conn: conn, user: user} do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      subscription = subscription!(user, %{status: "past_due", current_period_end: ends})

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      flag!(invoice)

      {:ok, view, html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")
      assert has_element?(view, "#subscription-payment-uncertain")
      assert html =~ invoice.invoice_number
      assert html =~ "may have gone through at EveryPay"

      view |> form("#subscription-confirm-no-payment", %{"checked" => "true"}) |> render_submit()

      assert Invoice.payment_uncertain(Billing.get_invoice!(invoice.uuid)) == nil
      assert [_job] = all_enqueued(worker: SubscriptionDunningWorker)
      refute has_element?(view, "#subscription-payment-uncertain")
    end

    test "Retry the charge is refused for a subscription set to cancel",
         %{conn: conn, user: user} do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      subscription =
        subscription!(user, %{
          status: "past_due",
          current_period_start: DateTime.add(ends, -30, :day),
          current_period_end: ends
        })

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      flag!(invoice)
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

      # Cancelled after the page was read: the stored row decides.
      {:ok, _} = Billing.cancel_subscription(Repo.get!(Subscription, subscription.uuid))

      view |> form("#subscription-confirm-no-payment", %{"checked" => "true"}) |> render_submit()

      assert view |> element("#flash-error") |> render() =~
               "will cancel at the end of the current billing period"

      assert Invoice.payment_uncertain(Billing.get_invoice!(invoice.uuid))
      assert all_enqueued(worker: SubscriptionDunningWorker) == []
    end

    test "the payment method card shows the provider's name, not its key",
         %{conn: conn, user: user} do
      {:ok, method} =
        Billing.create_payment_method(%{
          provider: "everypay",
          provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
          user_uuid: user.uuid,
          type: "card",
          brand: "visa",
          last4: "4242"
        })

      subscription = subscription!(user, %{payment_method_uuid: method.uuid})

      {:ok, _view, html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")
      assert html =~ ~r/Provider:\s+EveryPay/
    end

    test "Resume on a subscription paused past its period asks, with the charge and the date",
         %{conn: conn, user: user} do
      ended =
        DateTime.utc_now() |> DateTime.add(-5 * 86_400, :second) |> DateTime.truncate(:second)

      subscription = subscription!(user, %{status: "paused", current_period_end: ended})

      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")
      button = view |> element("#subscription-resume[data-confirm]") |> render()
      assert button =~ "5.00 EUR"
      assert button =~ "not credited"

      view |> element("#subscription-resume") |> render_click()
      resumed = Repo.get!(Subscription, subscription.uuid)
      assert resumed.status == "active"
      assert DateTime.compare(resumed.current_period_end, ended) == :gt
    end
  end

  describe "a subscription that is ending or has ended" do
    # A past-due subscription whose period invoice carries a mark.
    defp marked_subscription!(user, subscription_attrs, mark_reason \\ :timeout) do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

      {:ok, type} =
        Billing.create_subscription_type(%{
          name: "Plan",
          slug: "plan-#{System.unique_integer([:positive])}",
          price: Decimal.new("5.00"),
          currency: "EUR"
        })

      {:ok, subscription} =
        Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid, trial_days: 3})

      subscription =
        subscription
        |> Ecto.Changeset.change(
          Map.merge(%{status: "past_due", current_period_end: ends}, subscription_attrs)
        )
        |> Repo.update!()

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      {:ok, invoice} = Billing.put_payment_uncertain(invoice, "stripe", mark_reason)
      {subscription, invoice}
    end

    defp clear_mark(view) do
      view |> form("#invoice-confirm-no-payment", %{"checked" => "true"}) |> render_submit()
      view |> element("#flash-info") |> render()
    end

    test "the subscription page offers no retry, only the invoice", %{conn: conn, user: user} do
      for attrs <- [
            %{cancel_at_period_end: true},
            %{status: "cancelled", cancelled_at: DateTime.truncate(DateTime.utc_now(), :second)}
          ] do
        {subscription, invoice} = marked_subscription!(user, attrs)
        {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

        assert has_element?(view, "#subscription-payment-uncertain a[href*='#{invoice.uuid}']")
        refute has_element?(view, "#subscription-confirm-no-payment")
      end
    end

    test "a retry asked from a page read before the end says it has ended",
         %{conn: conn, user: user} do
      {subscription, invoice} = marked_subscription!(user, %{})
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

      {:ok, _} =
        Billing.cancel_subscription(Repo.get!(Subscription, subscription.uuid), immediately: true)

      view |> form("#subscription-confirm-no-payment", %{"checked" => "true"}) |> render_submit()

      assert view |> element("#flash-error") |> render() =~ "has ended"
      assert Invoice.payment_uncertain(Billing.get_invoice!(invoice.uuid))
    end

    test "clearing the mark of an ended one says the invoice is voided",
         %{conn: conn, user: user} do
      {_subscription, invoice} = marked_subscription!(user, %{status: "cancelled"})
      {:ok, view, html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

      assert html =~ "Clear and void the invoice"
      flash = clear_mark(view)

      assert flash =~ "voided"
      refute flash =~ "charged again"
      assert Billing.get_invoice!(invoice.uuid).status == "void"
      assert_activity_logged("billing.invoice_voided", resource_uuid: invoice.uuid)
    end

    test "says that the invoice stays open when it cannot be voided",
         %{conn: conn, user: user} do
      {_subscription, invoice} = marked_subscription!(user, %{status: "cancelled"})

      {:ok, _} =
        Billing.record_payment(
          invoice,
          %{amount: Decimal.new("2.00"), payment_method: "bank"},
          nil
        )

      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      flash = clear_mark(view)

      assert flash =~ "could not be voided and is still open"
      assert Billing.get_invoice!(invoice.uuid).status == "sent"
      refute_activity_logged("billing.invoice_voided", resource_uuid: invoice.uuid)
    end

    test "clearing the mark of one set to cancel promises no charge", %{conn: conn, user: user} do
      {_subscription, invoice} = marked_subscription!(user, %{cancel_at_period_end: true})
      {:ok, view, html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

      refute html =~ "allow charging again"
      flash = clear_mark(view)

      assert flash =~ "not charged again"
      refute flash =~ "paid or charged"
      assert Billing.get_invoice!(invoice.uuid).status == "sent"
    end

    test "a void refused while the charge is asked about names the time",
         %{conn: conn, user: user} do
      {_subscription, invoice} = marked_subscription!(user, %{}, :charge_unanswered)
      request = %{"first_sent_at" => DateTime.to_iso8601(DateTime.utc_now())}
      metadata = put_in(invoice.metadata, ["payment_uncertain", "request"], request)
      invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()

      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      render_click(view, "open_void_modal", %{})
      render_submit(view, "void_invoice", %{"reason" => "Test", "void_reviewed" => "true"})
      flash = view |> element("#flash-error") |> render()

      assert flash =~ "can be voided after"
      refute flash =~ "try again in a minute"
      assert Billing.get_invoice!(invoice.uuid).status == "sent"
    end
  end

  describe "a Stripe charge being asked about again" do
    test "says when it stops, and offers no clearing",
         %{conn: conn, user: user} do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      subscription = subscription!(user, %{status: "past_due", current_period_end: ends})

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      {:ok, flagged} = Billing.put_payment_uncertain(invoice, "stripe", :charge_unanswered)

      request = %{"first_sent_at" => DateTime.to_iso8601(DateTime.utc_now())}
      metadata = put_in(flagged.metadata, ["payment_uncertain", "request"], request)
      flagged |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()

      for {path, page} <- [
            {"/en/admin/billing/invoices/#{invoice.uuid}", "invoice"},
            {"/en/admin/billing/subscriptions/#{subscription.uuid}", "subscription"}
          ] do
        {:ok, view, _html} = live(conn, path)
        waiting = view |> element("##{page}-charge-in-progress") |> render()

        assert waiting =~ "repeated every hour until"
        refute has_element?(view, "##{page}-payment-uncertain")
        refute has_element?(view, "##{page}-confirm-no-payment")
      end
    end

    test "is not called a failed payment until it goes to an admin or is refused",
         %{conn: conn, user: user} do
      ends = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
      grace = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.truncate(:second)

      subscription =
        subscription!(user, %{
          status: "past_due",
          current_period_end: ends,
          grace_period_end: grace
        })

      {:ok, invoice} =
        Billing.create_invoice(user.uuid, %{
          subscription_uuid: subscription.uuid,
          total: Decimal.new("5.00"),
          currency: "EUR",
          status: "sent",
          metadata: %{"period_end" => DateTime.to_iso8601(ends)}
        })

      page = fn mark ->
        stored = Repo.get!(PhoenixKitBilling.Invoice, invoice.uuid)

        metadata =
          if mark,
            do: Map.put(stored.metadata, "payment_uncertain", mark),
            else: Map.delete(stored.metadata, "payment_uncertain")

        stored |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
        {:ok, _view, html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")
        html
      end

      mark = fn reason, hours ->
        at = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> DateTime.to_iso8601()

        %{
          "provider" => "stripe",
          "reason" => reason,
          "at" => at,
          "request" => %{"first_sent_at" => at}
        }
      end

      failed = "Payment Failed - Grace Period Active"

      # Waiting for the next request, and with one on its way.
      refute page.(mark.(":charge_unanswered", 0)) =~ failed
      refute page.(mark.(":charge_started", 0)) =~ failed

      # Handed to an admin, and refused.
      assert page.(mark.(":charge_unanswered", 24)) =~ failed
      assert page.(nil) =~ failed
    end
  end

  describe "the EveryPay account currency setting" do
    @path "/en/admin/settings/billing/providers"

    # Submitted as raw params: the menu would not let a test pick a value it lacks.
    defp save(view, currency) do
      view
      |> element("form[phx-submit=save_everypay]")
      |> render_submit(%{
        "mode" => "test",
        "api_username" => "",
        "api_secret" => "",
        "account_name" => "",
        "account_currency" => currency
      })
    end

    test "is stored upper-cased, refused when not a code, and blank removes it", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      assert save(view, " usd ") =~ "EveryPay settings saved"
      assert Settings.get_setting("billing_everypay_account_currency") == "USD"

      assert save(view, "EURO") =~ "three-letter code"
      assert Settings.get_setting("billing_everypay_account_currency") == "USD"

      save(view, "")
      assert Settings.get_setting("billing_everypay_account_currency", "") == ""
    end

    # A typo would make EveryPay unavailable for every invoice, without a word.
    test "offers the site's currencies and refuses a code that is not one", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      assert has_element?(view, "select#everypay-account-currency option[value=EUR]")
      refute has_element?(view, "input#everypay-account-currency")

      assert save(view, "EUX") =~ "one of the site&#39;s currencies"
      assert Settings.get_setting("billing_everypay_account_currency", "") == ""
    end
  end
end
