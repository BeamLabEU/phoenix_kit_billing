defmodule PhoenixKitBilling.ProviderReplyLogsTest do
  @moduledoc """
  A provider's reply holds what the buyer typed and what the provider wrote about them,
  so no log line carries it: a line names the kind of the failure and the record it is
  about. Each test puts `#{inspect("foreign text")}` wherever a reply has room for text
  and reads the whole log of the real path.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog
  import Ecto.Query

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Providers, Subscription, WebhookProcessor}
  alias PhoenixKitBilling.Providers.{PayPal, Stripe}
  alias PhoenixKitBilling.Providers.Types.{CheckoutSession, WebhookEventData}
  alias PhoenixKitBilling.Web.WebhookController

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  # No space, so that a line that keeps part of a text is caught too.
  @foreign "Zebra-Buyer@foreign.example"
  @text "Card of #{@foreign} was refused"

  @settings [
    {"billing_enabled", "true", "true"},
    {"billing_tax_enabled", "false", "false"},
    {"billing_stripe_enabled", "true", "false"},
    {"billing_stripe_secret_key", "sk_test_123", ""},
    {"billing_paypal_enabled", "true", "false"},
    {"billing_paypal_client_id", "client", ""},
    {"billing_paypal_client_secret", "secret", ""},
    {"billing_razorpay_enabled", "true", "false"},
    {"billing_razorpay_key_id", "rzp", ""},
    {"billing_razorpay_key_secret", "s", ""},
    {"billing_everypay_enabled", "true", "false"},
    {"billing_everypay_api_username", "test", ""},
    {"billing_everypay_api_secret", "secret", ""},
    {"billing_everypay_account_name", "EUR3D1", ""}
  ]

  @seams [:stripe_req_options, :paypal_req_options, :razorpay_req_options, :everypay_req_options]

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    for {key, value, _off} <- @settings, do: Settings.update_setting(key, value)

    for seam <- @seams do
      Application.put_env(:phoenix_kit_billing, seam, plug: {Req.Test, __MODULE__}, retry: false)
    end

    on_exit(fn ->
      for seam <- @seams, do: Application.delete_env(:phoenix_kit_billing, seam)
      for {key, _value, off} <- @settings, do: Settings.update_setting(key, off)
    end)

    :ok
  end

  # -- stubs --------------------------------------------------------------------

  defp answer(status, body) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp stripe_reply do
    %{
      "type" => "api_error",
      "code" => "processing_error",
      "message" => @text,
      "payment_method" => %{"billing_details" => %{"email" => @foreign}}
    }
  end

  defp stripe_error(status \\ 402), do: answer(status, %{"error" => stripe_reply()})

  defp everypay_error,
    do: answer(500, %{"error" => %{"code" => 4001, "message" => @text}})

  defp razorpay_error do
    Req.Test.stub(__MODULE__, fn
      %{request_path: "/v1/orders"} = conn ->
        Req.Test.json(conn, %{"id" => "order_1", "amount" => 500, "currency" => "EUR"})

      conn ->
        conn
        |> Plug.Conn.put_status(500)
        |> Req.Test.json(%{
          "error" => %{"code" => "SERVER_ERROR", "description" => @text, "reason" => "unknown"}
        })
    end)
  end

  defp paypal_body do
    %{
      "name" => "UNPROCESSABLE_ENTITY",
      "message" => @text,
      "details" => [%{"issue" => "INSTRUMENT_DECLINED", "description" => @text}],
      "debug_id" => "7a1fa8fc3c5b7"
    }
  end

  # -- records ------------------------------------------------------------------

  defp signup!(provider) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    user = fixture_user()

    {:ok, method} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: provider,
        provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

    {user, type, method}
  end

  # Active, with its period about to end and nothing billed for it yet.
  defp due!(provider) do
    {user, type, method} = signup!(provider)

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        payment_method_uuid: method.uuid,
        trial_days: 30
      })

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
    |> Repo.update!()
  end

  defp renew(subscription) do
    SubscriptionRenewalWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp dun(subscription) do
    stored = Repo.get!(Subscription, subscription.uuid)

    perform_job(SubscriptionDunningWorker, %{
      subscription_uuid: stored.uuid,
      period_end: DateTime.to_iso8601(stored.current_period_end)
    })
  end

  defp invoice!(attrs \\ %{}) do
    {:ok, invoice} =
      Billing.create_invoice(
        fixture_user(),
        Map.merge(%{total: Decimal.new("5.00"), currency: "EUR"}, attrs)
      )

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)
    invoice
  end

  defp paid_invoice! do
    {:ok, _} =
      Billing.record_payment(
        invoice!(),
        %{
          amount: Decimal.new("5.00"),
          payment_method: "stripe",
          provider_transaction_id: "ch_paid"
        },
        nil
      )
      |> then(fn {:ok, transaction} ->
        {:ok, Repo.get!(Invoice, transaction.invoice_uuid)}
      end)
  end

  # A refund of everything that the provider accepted, so that it can fail later.
  defp refunded!(invoice) do
    {:ok, _} =
      Billing.record_refund(
        invoice,
        %{
          amount: Decimal.new("5.00"),
          payment_method: "stripe",
          provider_transaction_id: "re_1",
          description: "r"
        },
        nil
      )
  end

  defp clean!(log) do
    refute log =~ "Zebra"
    refute log =~ "foreign.example"
    log
  end

  # -- the charges of a subscription ---------------------------------------------

  describe "a renewal and its dunning" do
    test "Stripe refused with a code of its own" do
      subscription = due!("stripe")
      stripe_error()

      log = clean!(capture_log(fn -> renew(subscription) end))

      assert log =~ "Stripe charge failed: type api_error, code processing_error"
      assert log =~ "Subscription #{subscription.uuid} renewal failed: "
      assert log =~ "code processing_error"

      log = clean!(capture_log(fn -> dun(subscription) end))

      assert log =~ "Dunning payment failed for subscription #{subscription.uuid}: "
      assert log =~ "code processing_error"
    end

    test "EveryPay, with a charge that may have gone through at the renewal" do
      subscription = due!("everypay")
      everypay_error()

      log = clean!(capture_log(fn -> renew(subscription) end))

      assert log =~ "EveryPay MIT charge failed: HTTP 500, code 4001"
      assert log =~ "Subscription #{subscription.uuid} renewal may have been charged: "
      assert log =~ "{:payment_uncertain, HTTP 500, code 4001}"
    end

    test "EveryPay, with a charge that may have gone through at the dunning" do
      subscription = due!("everypay")
      answer(200, %{"payment_state" => "failed"})
      capture_log(fn -> renew(subscription) end)
      everypay_error()

      log = clean!(capture_log(fn -> dun(subscription) end))

      assert log =~ "Dunning retry for subscription #{subscription.uuid} may have been charged: "
      assert log =~ "HTTP 500, code 4001"
    end

    # The one reply that names a currency of its own choosing.
    test "EveryPay, with a charge in something that is not a currency" do
      subscription = due!("everypay")

      answer(200, %{
        "payment_state" => "settled",
        "payment_reference" => "ref_1",
        "currency" => @text
      })

      log = clean!(capture_log(fn -> renew(subscription) end))

      assert log =~ "for invoice"
      assert log =~ "(EUR): not booked, held for an admin"
    end

    test "Razorpay, whose description is the reason it returns" do
      subscription = due!("razorpay")
      razorpay_error()

      log = clean!(capture_log(fn -> renew(subscription) end))

      assert log =~ "Razorpay API error: 500, code SERVER_ERROR, reason unknown"
      assert log =~ "Subscription #{subscription.uuid} renewal may have been charged: "
    end
  end

  describe "a first charge" do
    defp sign_up(provider) do
      {user, type, method} = signup!(provider)

      capture_log(fn ->
        Billing.create_subscription(user.uuid, %{
          subscription_type_uuid: type.uuid,
          payment_method_uuid: method.uuid,
          trial_days: 0
        })
      end)
    end

    test "that failed without a refusal" do
      stripe_error(401)

      log = clean!(sign_up("stripe"))

      assert log =~ ~r/First payment of subscription \S+ failed without a refusal: /
      assert log =~ "code processing_error"
    end

    test "that Stripe gave no clear answer for" do
      stripe_error(500)

      log = clean!(sign_up("stripe"))

      assert log =~ "Stripe gave no clear answer for invoice"
      assert log =~ "code processing_error"
    end

    test "that may have gone through" do
      everypay_error()

      log = clean!(sign_up("everypay"))

      assert log =~ ~r/First payment of subscription \S+ may have gone through/
      assert log =~ "HTTP 500, code 4001"
    end
  end

  # -- the providers' own lines ---------------------------------------------------

  describe "Stripe's own lines" do
    test "a checkout, a setup session, an expiry, a refund and a payment method" do
      invoice = invoice!()

      # The setup session needs a customer first; every other request is refused.
      Req.Test.stub(__MODULE__, fn
        %{request_path: "/v1/customers" <> _} = conn ->
          Req.Test.json(conn, %{"id" => "cus_1", "data" => []})

        conn ->
          conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => stripe_reply()})
      end)

      log =
        clean!(
          capture_log(fn ->
            opts = [success_url: "https://shop.test/ok", cancel_url: "https://shop.test/no"]
            assert {:error, _} = Providers.create_checkout_session(:stripe, invoice, opts)

            user = %{uuid: invoice.user_uuid, email: "buyer@shop.test"}
            assert {:error, _} = Providers.create_setup_session(:stripe, user, opts)

            assert {:error, _} = Providers.expire_checkout_session(:stripe, "cs_1")

            assert {:error, _} =
                     Providers.create_refund(:stripe, "ch_1", Decimal.new("1.00"),
                       currency: "EUR"
                     )

            assert {:error, _} =
                     Stripe.get_payment_method_details("pm_1")
          end)
        )

      for line <- [
            "Stripe checkout session creation failed: ",
            "Stripe setup session creation failed: ",
            "Stripe checkout session could not be expired: ",
            "Stripe refund failed: ",
            "Stripe get payment method failed: "
          ] do
        assert log =~ line <> "type api_error, code processing_error"
      end
    end

    test "a refund answered with something else" do
      id = "re_1Nispe2eZvKYlo2Cd31jOCgZ"
      answer(200, %{"object" => "refund", "id" => id, "receipt_email" => @foreign})

      log =
        clean!(
          capture_log(fn ->
            assert {:error, {:outcome_unknown, :unexpected_response}} =
                     Providers.create_refund(:stripe, "ch_1", Decimal.new("1.00"),
                       currency: "EUR"
                     )
          end)
        )

      assert log =~ "Stripe refund response missing an expected field (refund #{id})"
    end
  end

  describe "a reply that is not the object asked for" do
    test "to a Stripe refund still answers, and names no text" do
      Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 200, @text) end)

      log =
        clean!(
          capture_log(fn ->
            assert {:error, {:outcome_unknown, :unexpected_response}} =
                     Providers.create_refund(:stripe, "ch_1", Decimal.new("1.00"),
                       currency: "EUR"
                     )
          end)
        )

      assert log =~ "Stripe refund response missing an expected field (refund none)"
    end
  end

  describe "PayPal's own lines" do
    test "a refused sign-in" do
      answer(401, %{"error" => "invalid_client", "error_description" => @text})
      invoice = invoice!()

      log =
        clean!(
          capture_log(fn ->
            assert {:error, _} =
                     PayPal.create_checkout_session(invoice,
                       success_url: "https://shop.test/ok",
                       cancel_url: "https://shop.test/no"
                     )
          end)
        )

      assert log =~ "PayPal OAuth error: 401, error invalid_client"
    end

    test "a refused request" do
      Req.Test.stub(__MODULE__, fn
        %{request_path: "/v1/oauth2/token"} = conn ->
          Req.Test.json(conn, %{"access_token" => "token"})

        conn ->
          conn |> Plug.Conn.put_status(422) |> Req.Test.json(paypal_body())
      end)

      invoice = invoice!()

      log =
        clean!(
          capture_log(fn ->
            assert {:error, _} =
                     PayPal.create_checkout_session(invoice,
                       success_url: "https://shop.test/ok",
                       cancel_url: "https://shop.test/no"
                     )
          end)
        )

      assert log =~
               "PayPal API error: 422, name UNPROCESSABLE_ENTITY, issue INSTRUMENT_DECLINED, " <>
                 "debug_id 7a1fa8fc3c5b7"
    end
  end

  describe "EveryPay's own lines" do
    test "a checkout without a payment link, and a refused one" do
      invoice = invoice!()
      opts = [success_url: "https://shop.test/ok"]

      answer(200, %{"payment_state" => "initial", "email" => @foreign})

      log =
        clean!(
          capture_log(fn ->
            assert {:error, :invalid_response} =
                     Providers.create_checkout_session(:everypay, invoice, opts)
          end)
        )

      assert log =~ "EveryPay oneoff response missing payment_link: payment_state initial"

      everypay_error()

      log =
        clean!(
          capture_log(fn ->
            assert {:error, _} = Providers.create_checkout_session(:everypay, invoice, opts)

            assert {:error, _} =
                     Providers.create_refund(:everypay, "ref_1", Decimal.new("1.00"),
                       currency: "EUR"
                     )
          end)
        )

      assert log =~ "EveryPay checkout session creation failed: HTTP 500, code 4001"
      assert log =~ "EveryPay refund failed: HTTP 500, code 4001"
    end
  end

  describe "a refund at the provider" do
    test "that Stripe refused keeps the invoice number and the kind" do
      {:ok, invoice} = paid_invoice!()
      stripe_error(400)

      log =
        clean!(capture_log(fn -> assert {:error, _} = Billing.refund_at_provider(invoice) end))

      assert log =~ "refused the refund of "
      assert log =~ "on invoice #{invoice.invoice_number}: type api_error, code processing_error"
    end

    test "that was made and could not be booked keeps the refund id" do
      {:ok, invoice} = paid_invoice!()

      # The ledger refuses a refund larger than what is paid, changed while the provider
      # was asked.
      Req.Test.stub(__MODULE__, fn conn ->
        Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
          set: [paid_amount: Decimal.new("0")]
        )

        Req.Test.json(conn, %{
          "id" => "re_1",
          "status" => "succeeded",
          "amount" => 500,
          "currency" => "eur",
          "receipt_email" => @foreign
        })
      end)

      log = clean!(capture_log(fn -> Billing.refund_at_provider(invoice) end))

      assert log =~ "refund re_1 of "
      assert log =~ "was made but NOT recorded: :"
    end
  end

  describe "the EveryPay callback" do
    test "whose payment cannot be fetched keeps the status of the reply" do
      everypay_error()

      log =
        clean!(
          capture_log(fn ->
            conn =
              WebhookController.everypay(
                Phoenix.ConnTest.build_conn(),
                %{"payment_reference" => "ref_1"}
              )

            assert conn.status == 400
          end)
        )

      assert log =~ "EveryPay callback processing failed: HTTP 500, code 4001"
    end
  end

  # -- billing's lines about a provider's refusal ------------------------------------

  describe "a void whose checkout session cannot be closed" do
    test "keeps the invoice number and the kind" do
      invoice = invoice!()

      session = %CheckoutSession{
        id: "cs_1",
        url: "https://checkout.stripe.test/cs_1",
        provider: :stripe,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      }

      :ok = Billing.record_checkout_session(invoice, :stripe, session)
      stripe_error(500)

      log =
        clean!(
          capture_log(fn ->
            assert {:error, {:checkout_not_closed, _}} =
                     Billing.void_invoice(Repo.get!(Invoice, invoice.uuid))
          end)
        )

      assert log =~ "Invoice #{invoice.invoice_number} not voided"
      assert log =~ "code processing_error"
    end
  end

  describe "a checkout session that stays open" do
    defp session(id) do
      %CheckoutSession{
        id: id,
        url: "https://checkout.stripe.test/#{id}",
        provider: :stripe,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      }
    end

    @stripe_kind "type api_error, code processing_error"

    test "when a newer one replaced it" do
      invoice = invoice!()
      :ok = Billing.record_checkout_session(invoice, :stripe, session("cs_1"))
      stripe_error(500)

      log =
        clean!(
          capture_log(fn ->
            stored = Repo.get!(Invoice, invoice.uuid)

            assert {:error, :payment_service_unanswered} =
                     Billing.record_checkout_session(stored, :stripe, session("cs_2"))
          end)
        )

      assert log =~ "its stripe checkout session cs_1 could not be closed: " <> @stripe_kind
    end

    test "when it could not be recorded" do
      invoice = invoice!()

      # The invoice is voided while the provider makes the session.
      Req.Test.stub(__MODULE__, fn
        %{method: "POST", request_path: "/v1/checkout/sessions"} = conn ->
          Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
            set: [status: "void"]
          )

          Req.Test.json(conn, %{
            "id" => "cs_1",
            "url" => "https://checkout.stripe.test/cs_1",
            "expires_at" => System.os_time(:second) + 3600
          })

        conn ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => stripe_reply()})
      end)

      opts = [success_url: "https://shop.test/ok", cancel_url: "https://shop.test/no"]

      log =
        clean!(
          capture_log(fn ->
            assert {:error, _} = Billing.create_checkout_session(invoice, :stripe, opts)
          end)
        )

      assert log =~
               "Checkout session cs_1 could not be recorded on its invoice and could not be " <>
                 "closed: " <> @stripe_kind
    end

    test "when a full refund voided its invoice" do
      invoice = invoice!()

      {:ok, _} =
        Billing.record_payment(
          invoice,
          %{
            amount: Decimal.new("2.00"),
            payment_method: "stripe",
            provider_transaction_id: "ch_1"
          },
          nil
        )

      invoice = Repo.get!(Invoice, invoice.uuid)
      :ok = Billing.record_checkout_session(invoice, :stripe, session("cs_1"))
      stripe_error(500)

      log =
        clean!(
          capture_log(fn ->
            assert {:ok, _} =
                     Billing.record_refund(
                       invoice,
                       %{amount: Decimal.new("2.00"), payment_method: "stripe", description: "r"},
                       nil
                     )
          end)
        )

      assert log =~
               "was voided by a full refund with its stripe checkout session cs_1 still open: " <>
                 @stripe_kind
    end

    test "when its subscription ended" do
      subscription = due!("stripe")
      stripe_error()
      capture_log(fn -> renew(subscription) end)

      invoice = Repo.one!(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid))
      :ok = Billing.record_checkout_session(invoice, :stripe, session("cs_1"))

      Repo.update_all(from(s in Subscription, where: s.uuid == ^subscription.uuid),
        set: [renewal_attempts: 99]
      )

      stripe_error(500)

      # Dunning leaves such a subscription to an admin; ending it outright does not ask.
      stored = Repo.get!(Subscription, subscription.uuid)

      log =
        clean!(capture_log(fn -> SubscriptionCharge.end_subscription(stored, "test") end))

      assert log =~
               "Invoice #{invoice.invoice_number} left open on ended subscription " <>
                 "#{subscription.uuid}: {:checkout_not_closed, " <> @stripe_kind <> "}"
    end
  end

  # Telemetry handler: the invoice stops being paid right after the job looked at it.
  def unpay_after_look(_event, _measurements, %{source: "phoenix_kit_invoices"}, config) do
    :telemetry.detach(config.handler)

    Repo.update_all(from(i in Invoice, where: i.uuid == ^config.uuid), set: [status: "sent"])
  end

  def unpay_after_look(_event, _measurements, _metadata, _config), do: :ok

  describe "a period that stops being paid while the retry looks" do
    test "keeps the provider's kind of the decline" do
      subscription = due!("stripe")
      stripe_error()
      capture_log(fn -> renew(subscription) end)

      invoice = Repo.one!(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid))
      Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid), set: [status: "paid"])

      handler = {__MODULE__, subscription.uuid}

      :telemetry.attach(
        handler,
        [:phoenix_kit_billing, :test, :repo, :query],
        &__MODULE__.unpay_after_look/4,
        %{handler: handler, uuid: invoice.uuid}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      log = clean!(capture_log(fn -> dun(subscription) end))

      assert log =~
               "Subscription #{subscription.uuid} period is no longer paid: " <>
                 "type api_error, code processing_error"
    end
  end

  # -- the webhooks ---------------------------------------------------------------

  describe "a webhook" do
    test "of a failed payment keeps the invoice and the provider's code" do
      invoice = invoice!()

      event = %WebhookEventData{
        provider: :stripe,
        event_id: "evt_failed",
        type: "payment.failed",
        data: %{
          invoice_uuid: invoice.uuid,
          error_code: "card_declined",
          error_message: @text
        }
      }

      log = clean!(capture_log(fn -> WebhookProcessor.process(event) end))

      assert log =~ "Payment failed for invoice #{invoice.uuid}: card_declined"
    end

    defp webhook(type, data) do
      %WebhookEventData{
        provider: :stripe,
        event_id: "evt_#{System.unique_integer([:positive])}",
        type: type,
        data: data
      }
    end

    defp logged(event), do: clean!(capture_log(fn -> WebhookProcessor.process(event) end))

    test "with a text where a code goes writes none of it" do
      invoice = invoice!()
      # Some of these lines are information, below the level the tests log at.
      Logger.put_module_level(WebhookProcessor, :info)
      on_exit(fn -> Logger.delete_module_level(WebhookProcessor) end)

      assert logged(webhook("payment.failed", %{invoice_uuid: invoice.uuid, error_code: @text})) =~
               "Payment failed for invoice #{invoice.uuid}: an unexpected answer"

      assert logged(
               webhook("checkout.completed", %{
                 mode: "payment",
                 invoice_uuid: invoice.uuid,
                 session_id: "cs_1",
                 payment_status: @text
               })
             ) =~ "completed with payment_status an unexpected answer"

      assert logged(webhook("checkout.completed", %{mode: @text, session_id: "cs_2"})) =~
               "Unhandled checkout.completed mode: "

      assert logged(
               webhook("refund.failed", %{
                 refund_id: "re_unknown",
                 status: @text,
                 failure_reason: "expired_or_canceled_card"
               })
             ) =~ "refund re_unknown an unexpected answer (expired_or_canceled_card)"

      log =
        logged(
          webhook("payment.succeeded", %{
            invoice_uuid: invoice.uuid,
            charge_id: "ch_text_currency",
            amount: 100,
            currency: @text
          })
        )

      assert log =~ "webhook amount currency an unexpected answer is not in this shop's"
      assert log =~ "not booked (currency_mismatch): 5.00 an unexpected answer, charge "
    end

    test "of a refund total in a text for its currency writes none of it" do
      {:ok, _invoice} = paid_invoice!()

      event =
        webhook("refund.created", %{
          charge_id: "ch_paid",
          amount_refunded_total: 100,
          currency: @text
        })

      assert logged(event) =~ "reports 100 in an unexpected answer, which this shop's"
    end

    test "of a failed refund with a text for its status writes none of it" do
      {:ok, invoice} = paid_invoice!()
      refunded!(invoice)
      answer(200, %{"object" => "charge", "amount_refunded" => 0, "currency" => "eur"})

      event =
        webhook("refund.failed", %{
          refund_id: "re_1",
          charge_id: "ch_paid",
          status: @text,
          failure_reason: "expired_or_canceled_card"
        })

      assert logged(event) =~ "refund re_1 an unexpected answer (expired_or_canceled_card)"
    end

    test "of a failed refund whose payment cannot be read back keeps the kind" do
      {:ok, invoice} = paid_invoice!()
      refunded!(invoice)
      stripe_error(500)

      event =
        webhook("refund.failed", %{
          refund_id: "re_1",
          charge_id: "ch_paid",
          status: "failed",
          failure_reason: "expired_or_canceled_card"
        })

      assert logged(event) =~
               "the event is failed for a redelivery): " <>
                 "{:error, type api_error, code processing_error}"
    end

    # EveryPay sends its processing errors as a list of maps.
    test "of a failed payment with a list for its message is processed" do
      invoice = invoice!()

      event = %WebhookEventData{
        provider: :everypay,
        event_id: "evt_list",
        type: "payment.failed",
        data: %{
          invoice_uuid: invoice.uuid,
          error_code: "failed",
          error_message: [%{"code" => 4001, "message" => @text}]
        }
      }

      log = clean!(capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end))

      assert log =~ "Payment failed for invoice #{invoice.uuid}: failed"
    end

    test "that the processing raised on keeps the kind and the place" do
      event = %WebhookEventData{
        provider: :stripe,
        event_id: "evt_raise",
        type: "refund.created",
        data: {@text}
      }

      log =
        clean!(
          capture_log(fn ->
            assert {:error, :processing_error} = WebhookProcessor.process(event)
          end)
        )

      assert log =~ "Webhook processing error: BadMapError"
      assert log =~ "webhook_processor.ex"
    end
  end
end
