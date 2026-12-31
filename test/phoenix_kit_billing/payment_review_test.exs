defmodule PhoenixKitBilling.PaymentReviewTest do
  @moduledoc """
  Payments that must not be booked as they came, and charges that may have gone
  through: the final-round decisions BI2 and BI4 (see
  `dev_docs/plans/2026-12-26-design-decisions.md`).

    * A payment in another currency than the invoice's is held for an admin, not
      booked: the invoice would read paid in its own currency for money taken in
      another.
    * A second payment on a paid invoice, and a payment for more than is left, are
      kept on the invoice and the admins are told: someone has to refund them.
    * A charge on a provider that honours no idempotency key (EveryPay here) that
      ends without a clear answer is not retried by dunning: it may have taken the
      money, and a retry would take it again.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  alias PhoenixKitBilling.{
    Invoice,
    PaymentMethod,
    Providers,
    Subscription,
    Transaction,
    WebhookEvent,
    WebhookProcessor
  }

  alias PhoenixKitBilling.Providers.EveryPay

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  @everypay ~w(enabled api_username api_secret account_name)

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Notifications.enable_system()

    for {field, value} <- Enum.zip(@everypay, ~w(true test secret EUR3D1)) do
      Settings.update_setting("billing_everypay_" <> field, value)
    end

    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")

    for key <- [:everypay_req_options, :stripe_req_options] do
      Application.put_env(:phoenix_kit_billing, key, plug: {Req.Test, __MODULE__})
    end

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :everypay_req_options)
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_everypay_enabled", "false")
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.delete_setting("billing_everypay_account_currency")
    end)

    # The first user is the Owner: the admin alerts have an audience.
    admin = fixture_user()
    %{admin: admin}
  end

  # -- helpers ------------------------------------------------------------------

  defp stub(answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:request, conn.request_path})
      answer.(conn)
    end)
  end

  defp requests(acc \\ []) do
    receive do
      {:request, path} -> requests([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp mit_answer(attrs) do
    fn conn ->
      Req.Test.json(
        conn,
        Map.merge(%{"payment_state" => "settled", "payment_reference" => "ep_ref_1"}, attrs)
      )
    end
  end

  defp sent_invoice!(currency \\ "EUR", total \\ "100.00") do
    customer = fixture_user()

    {:ok, invoice} =
      Billing.create_invoice(customer.uuid, %{total: Decimal.new(total), currency: currency})

    {:ok, sent} = invoice |> Invoice.status_changeset("sent") |> Repo.update()
    sent
  end

  defp stripe_checkout(invoice, event_id, attrs) do
    %{
      event_id: event_id,
      provider: :stripe,
      type: "checkout.completed",
      data:
        Map.merge(
          %{mode: "payment", invoice_uuid: invoice.uuid, amount_total: 10_000, currency: "eur"},
          attrs
        )
    }
  end

  defp texts(user) do
    {rows, _total} = Notifications.list_for_user(user.uuid)
    Enum.map(rows, & &1.metadata["notification_text"])
  end

  defp ledger(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid))
  end

  defp subscription!(provider) do
    user = fixture_user()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    {:ok, method} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: provider,
        provider_payment_method_id: "tok_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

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
    SubscriptionDunningWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp reload(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp period_invoice(subscription) do
    Repo.one!(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid))
  end

  defp dunning_jobs, do: all_enqueued(worker: SubscriptionDunningWorker)

  defp razorpay_error(status, error) do
    stub(fn
      %{request_path: "/v1/orders"} = conn ->
        Req.Test.json(conn, %{"id" => "order_1", "amount" => 500, "currency" => "EUR"})

      conn ->
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => error})
    end)
  end

  # A subscription at its first charge: no trial, so create_subscription/2 charges now.
  defp signup_params!(provider) do
    user = fixture_user()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    {:ok, method} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: provider,
        provider_payment_method_id: "tok_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

    {user, type, method}
  end

  # -- BI2: currency ------------------------------------------------------------

  describe "a payment in another currency than the invoice's" do
    test "is held, not booked; the event is handled and the admins are told", %{admin: admin} do
      invoice = sent_invoice!()

      log =
        capture_log([level: :error], fn ->
          assert {:ok, :payment_held} =
                   WebhookProcessor.process(
                     stripe_checkout(invoice, "evt_usd_1", %{
                       currency: "usd",
                       payment_intent_id: "pi_usd_1"
                     })
                   )
        end)

      assert log =~ "currency_mismatch"

      stored = Billing.get_invoice!(invoice.uuid)
      assert stored.status == "sent"
      assert Decimal.equal?(stored.paid_amount, 0)
      assert ledger(invoice) == []

      assert [
               %{
                 "reason" => "currency_mismatch",
                 "currency" => "USD",
                 "amount" => amount,
                 "amount_minor" => 10_000,
                 "charge_id" => "pi_usd_1",
                 "event_id" => "evt_usd_1"
               }
             ] = Invoice.unbooked_payments(stored)

      assert Decimal.equal?(amount, "100")
      assert Invoice.payment_under_review?(stored)

      # Answered as processed: a redelivery cannot change the currency.
      assert %WebhookEvent{processed: true} = Repo.get_by!(WebhookEvent, event_id: "evt_usd_1")
      assert [text] = texts(admin)
      assert text =~ "another currency"

      # Another event for the same payment adds nothing.
      assert {:ok, :payment_held} =
               WebhookProcessor.process(
                 stripe_checkout(invoice, "evt_usd_2", %{
                   currency: "usd",
                   payment_intent_id: "pi_usd_1"
                 })
               )

      assert [_one] = Invoice.unbooked_payments(Billing.get_invoice!(invoice.uuid))
    end

    test "in the same currency in another case is booked" do
      invoice = sent_invoice!()

      assert {:ok, %Invoice{status: "paid"}} =
               WebhookProcessor.process(
                 stripe_checkout(invoice, "evt_eur", %{payment_intent_id: "pi_eur"})
               )
    end

    test "a Stripe Adaptive Pricing session is read in its creation currency, and booked" do
      invoice = sent_invoice!()

      payload = %{
        "id" => "evt_adaptive",
        "type" => "checkout.session.completed",
        "data" => %{
          "object" => %{
            "id" => "cs_adaptive",
            "mode" => "payment",
            "payment_status" => "paid",
            "payment_intent" => "pi_adaptive",
            # What the customer was shown: dollars.
            "currency" => "usd",
            "amount_total" => 11_000,
            "currency_conversion" => %{
              "source_currency" => "eur",
              "amount_total" => 10_000,
              "fx_rate" => "1.1"
            },
            "metadata" => %{"invoice_uuid" => invoice.uuid}
          }
        }
      }

      {:ok, event} = Providers.handle_webhook_event(:stripe, payload)
      assert event.data.currency == "eur"
      assert event.data.amount_total == 10_000

      assert {:ok, %Invoice{status: "paid"} = paid} = WebhookProcessor.process(event)
      assert Decimal.equal?(paid.paid_amount, "100.00")
    end

    test "taken by a renewal is not booked: the subscription waits for an admin" do
      subscription = subscription!("everypay")
      stub(mit_answer(%{"currency" => "USD"}))

      capture_log(fn ->
        assert {:ok, _} = renew(subscription)
      end)

      assert reload(subscription).status == "past_due"
      assert dunning_jobs() == []

      invoice = period_invoice(subscription)
      assert invoice.status == "sent"
      assert ledger(invoice) == []

      assert [%{"reason" => "currency_mismatch", "currency" => "USD", "charge_id" => "ep_ref_1"}] =
               Invoice.unbooked_payments(invoice)
    end

    test "a checkout for an invoice whose payment is held is refused" do
      invoice = sent_invoice!()

      capture_log(fn ->
        WebhookProcessor.process(
          stripe_checkout(invoice, "evt_held", %{currency: "usd", payment_intent_id: "pi_held"})
        )
      end)

      assert {:error, :payment_under_review} =
               Billing.create_checkout_session(invoice, :stripe, success_url: "https://x.test/")

      assert requests() == []
    end

    test "dealt with by an admin, the hold is lifted and the entry kept" do
      invoice = sent_invoice!()

      capture_log(fn ->
        WebhookProcessor.process(
          stripe_checkout(invoice, "evt_res", %{currency: "usd", payment_intent_id: "pi_res"})
        )
      end)

      assert {:ok, resolved} = Billing.resolve_unbooked_payment(invoice, 0)
      refute Invoice.payment_under_review?(resolved)
      assert [%{"resolved_at" => at}] = Invoice.unbooked_payments(resolved)
      assert is_binary(at)
      assert {:error, :already_recorded} = Billing.resolve_unbooked_payment(invoice, 0)
      assert {:error, :not_found} = Billing.resolve_unbooked_payment(invoice, 5)
    end
  end

  describe "the EveryPay account currency" do
    test "when set, refuses an invoice in another currency before any request" do
      Settings.update_setting("billing_everypay_account_currency", "eur")
      stub(mit_answer(%{}))
      invoice = sent_invoice!("USD")

      assert {:error, :currency_not_supported} =
               Providers.create_checkout_session(:everypay, invoice,
                 success_url: "https://x.test/"
               )

      method = %PaymentMethod{provider: "everypay", provider_payment_method_id: "tok"}

      assert {:error, :currency_not_supported} =
               EveryPay.charge_payment_method(method, Decimal.new("5"), currency: "USD")

      assert requests() == []
      assert SubscriptionCharge.refusal?(:currency_not_supported)

      refute Providers.supports_currency?(:everypay, "USD")
      assert Providers.supports_currency?(:everypay, "EUR")
      assert Providers.supports_currency?(:stripe, "USD")
      refute :everypay in Providers.list_checkout_providers_for(invoice)
    end

    test "blank refuses nothing" do
      assert EveryPay.account_currency() == nil
      assert Providers.supports_currency?(:everypay, "USD")
      assert :everypay in Providers.list_checkout_providers_for(%{currency: "USD"})
    end
  end

  # -- BI4: second payments ------------------------------------------------------

  describe "a payment on an invoice that is already paid" do
    test "by another charge is kept on the invoice and the admins are told", %{admin: admin} do
      invoice = sent_invoice!()

      assert {:ok, %Invoice{status: "paid"}} =
               WebhookProcessor.process(
                 stripe_checkout(invoice, "evt_first", %{payment_intent_id: "pi_first"})
               )

      # The same payment told again by another event: nothing to say.
      assert {:ok, :already_paid} =
               WebhookProcessor.process(
                 stripe_checkout(invoice, "evt_first_again", %{payment_intent_id: "pi_first"})
               )

      assert Invoice.unbooked_payments(Billing.get_invoice!(invoice.uuid)) == []

      log =
        capture_log([level: :error], fn ->
          assert {:ok, :payment_held} =
                   WebhookProcessor.process(
                     stripe_checkout(invoice, "evt_second", %{payment_intent_id: "pi_second"})
                   )
        end)

      assert log =~ "second_payment"

      stored = Billing.get_invoice!(invoice.uuid)

      assert [%{"reason" => "second_payment", "charge_id" => "pi_second"}] =
               Invoice.unbooked_payments(stored)

      assert [_one_booked] = ledger(invoice)
      assert Enum.any?(texts(admin), &(&1 =~ "Second payment received"))
    end

    test "for more than is left is held, and the event is handled" do
      invoice = sent_invoice!()

      {:ok, _} =
        Billing.record_payment(
          invoice,
          %{amount: Decimal.new("60.00"), payment_method: "bank"},
          nil
        )

      capture_log(fn ->
        assert {:ok, :payment_held} =
                 WebhookProcessor.process(
                   stripe_checkout(invoice, "evt_over", %{payment_intent_id: "pi_over"})
                 )
      end)

      stored = Billing.get_invoice!(invoice.uuid)
      assert Decimal.equal?(stored.paid_amount, "60.00")
      assert [%{"reason" => "exceeds_remaining"}] = Invoice.unbooked_payments(stored)
      assert %WebhookEvent{processed: true} = Repo.get_by!(WebhookEvent, event_id: "evt_over")
    end
  end

  # -- BI4: uncertain charges -------------------------------------------------------

  describe "a renewal on EveryPay that ends without a clear answer" do
    test "a timeout: past due, flagged, admins told, and no dunning", %{admin: admin} do
      subscription = subscription!("everypay")
      stub(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn -> assert {:ok, %Subscription{status: "past_due"}} = renew(subscription) end)

      assert dunning_jobs() == []
      invoice = period_invoice(subscription)
      assert %{"provider" => "everypay", "reason" => reason} = Invoice.payment_uncertain(invoice)
      assert reason =~ "timeout"
      assert Invoice.payment_under_review?(invoice)
      assert Enum.any?(texts(admin), &(&1 =~ "may have gone through"))

      # Nothing charges it, even a retry run by hand.
      requests()
      capture_log(fn -> dun(subscription) end)
      assert requests() == []
      assert reload(subscription).status == "past_due"

      # An admin checked: no money taken. The flag goes and a retry is queued now.
      assert {:ok, cleared} = Billing.confirm_no_payment_taken(invoice)
      assert Invoice.payment_uncertain(cleared) == nil
      assert [job] = dunning_jobs()

      assert job.args["period_end"] ==
               DateTime.to_iso8601(reload(subscription).current_period_end)
    end

    test "with a grace period that cannot be read: past due, flagged, and asked once" do
      Settings.update_setting("billing_subscription_grace_days", "abc")
      subscription = subscription!("everypay")
      stub(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn -> assert {:ok, %Subscription{status: "past_due"}} = renew(subscription) end)

      assert [_charge] = requests()
      past_due = reload(subscription)
      assert past_due.status == "past_due"
      assert_in_delta DateTime.diff(past_due.grace_period_end, DateTime.utc_now()), 3 * 86_400, 60
      assert Invoice.payment_uncertain(period_invoice(subscription))
      assert dunning_jobs() == []

      capture_log(fn -> dun(past_due) end)
      assert requests() == []
      assert Invoice.payment_uncertain(period_invoice(subscription))
    end

    test "a check made before a newer uncertain charge does not clear it" do
      subscription = subscription!("everypay")
      stub(&Req.Test.transport_error(&1, :timeout))
      capture_log(fn -> renew(subscription) end)

      # Two tabs show the first attempt; one confirms, and the retry times out too.
      stale = period_invoice(subscription)
      assert {:ok, _} = Billing.confirm_no_payment_taken(stale)
      Repo.delete_all(Oban.Job)
      capture_log(fn -> assert {:ok, {:payment_uncertain, _}} = dun(subscription) end)
      second = Invoice.payment_uncertain(period_invoice(subscription))

      # The other tab's word is about the first attempt, not about this one.
      assert {:error, :payment_uncertain} = Billing.confirm_no_payment_taken(stale)
      assert Invoice.payment_uncertain(period_invoice(subscription)) == second
      assert dunning_jobs() == []
    end

    test "confirming twice queues one retry" do
      subscription = subscription!("everypay")
      stub(&Req.Test.transport_error(&1, :timeout))
      capture_log(fn -> renew(subscription) end)
      invoice = period_invoice(subscription)

      assert {:ok, _} = Billing.confirm_no_payment_taken(invoice)
      assert [_job] = dunning_jobs()
      Repo.delete_all(Oban.Job)

      assert {:ok, _} = Billing.confirm_no_payment_taken(invoice)
      assert dunning_jobs() == []
    end

    test "a state that is not final is flagged the same way" do
      subscription = subscription!("everypay")
      stub(mit_answer(%{"payment_state" => "sent_for_processing"}))

      capture_log(fn -> renew(subscription) end)

      assert dunning_jobs() == []
      assert Invoice.payment_uncertain(period_invoice(subscription))
    end

    test "a refusal moved no money: dunning as before, no flag" do
      subscription = subscription!("everypay")
      stub(mit_answer(%{"payment_state" => "failed"}))

      capture_log(fn -> renew(subscription) end)

      assert [_job] = dunning_jobs()
      assert Invoice.payment_uncertain(period_invoice(subscription)) == nil
    end

    test "a dunning retry that times out schedules no next retry" do
      subscription = subscription!("everypay")
      stub(mit_answer(%{"payment_state" => "failed"}))
      capture_log(fn -> renew(subscription) end)
      Repo.delete_all(Oban.Job)

      stub(&Req.Test.transport_error(&1, :timeout))
      capture_log(fn -> assert {:ok, {:payment_uncertain, _}} = dun(subscription) end)

      assert dunning_jobs() == []
      assert Invoice.payment_uncertain(period_invoice(subscription))
    end

    test "a dunning run neither charges nor ends the subscription while the charge is uncertain" do
      subscription = subscription!("everypay")
      stub(&Req.Test.transport_error(&1, :timeout))
      capture_log(fn -> renew(subscription) end)

      assert Invoice.payment_uncertain(period_invoice(subscription))

      # Grace ran out and the attempts are exhausted; a job fired by hand all the
      # same (the moduledoc's manual trigger). The flag, not the calendar, decides.
      subscription =
        subscription
        |> Ecto.Changeset.change(%{
          grace_period_end:
            DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second),
          renewal_attempts: 99
        })
        |> Repo.update!()

      requests()

      capture_log(fn -> assert {:ok, :payment_uncertain} = dun(subscription) end)

      assert requests() == []
      assert reload(subscription).status == "past_due"
      assert period_invoice(subscription).status == "sent"
      assert dunning_jobs() == []
    end

    test "on Stripe, a timeout is asked again with the same request, not left to an admin" do
      subscription = subscription!("stripe")
      stub(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn -> renew(subscription) end)

      assert [_job] = dunning_jobs()

      assert %{"reason" => ":charge_unanswered", "request" => %{"key" => _}} =
               Invoice.payment_uncertain(period_invoice(subscription))
    end

    test "a first payment that times out is left past due with no retry" do
      user = fixture_user()

      {:ok, type} =
        Billing.create_subscription_type(%{
          name: "Plan",
          slug: "plan-#{System.unique_integer([:positive])}",
          price: Decimal.new("5.00"),
          currency: "EUR"
        })

      {:ok, method} =
        %PaymentMethod{}
        |> PaymentMethod.changeset(%{
          provider: "everypay",
          provider_payment_method_id: "tok_first",
          user_uuid: user.uuid,
          status: "active"
        })
        |> Repo.insert()

      stub(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn ->
        assert {:error, {:payment_uncertain, _}} =
                 Billing.create_subscription(user.uuid, %{
                   subscription_type_uuid: type.uuid,
                   payment_method_uuid: method.uuid,
                   trial_days: 0
                 })
      end)

      subscription = Repo.one!(from(s in Subscription, where: s.user_uuid == ^user.uuid))
      assert subscription.status == "past_due"
      assert dunning_jobs() == []
      assert Invoice.payment_uncertain(period_invoice(subscription))
    end
  end

  describe "a past-due invoice with a held payment" do
    # Declined, then the customer pays it on its page, in another currency.
    setup do
      subscription = subscription!("everypay")
      stub(mit_answer(%{"payment_state" => "failed"}))
      capture_log(fn -> renew(subscription) end)
      Repo.delete_all(Oban.Job)

      invoice = period_invoice(subscription)
      charge = %{provider: :everypay, charge_id: "ep_page", amount: Decimal.new("5.00")}

      {:ok, _} =
        Billing.record_unbooked_payment(
          invoice,
          Map.merge(charge, %{currency: "USD", event_id: "evt_page"}),
          "currency_mismatch"
        )

      stub(mit_answer(%{}))
      requests()
      %{subscription: reload(subscription)}
    end

    test "is not charged by dunning until an admin dealt with it", %{subscription: subscription} do
      assert {:ok, :payment_under_review} = dun(subscription)
      assert requests() == []
      assert reload(subscription).status == "past_due"
      assert [_tomorrow] = dunning_jobs()

      {:ok, _} = Billing.resolve_unbooked_payment(period_invoice(subscription), 0)
      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert ["/api/v4/payments/mit"] = requests()
    end

    test "does not end the subscription when the grace period runs out", ctx do
      yesterday = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.truncate(:second)

      subscription =
        ctx.subscription
        |> Ecto.Changeset.change(grace_period_end: yesterday)
        |> Repo.update!()

      assert {:ok, :payment_under_review} = dun(subscription)
      assert reload(subscription).status == "past_due"
      assert period_invoice(subscription).status == "sent"
    end
  end

  describe "a renewal on Razorpay" do
    setup do
      for {key, value} <- [{"enabled", "true"}, {"key_id", "rzp"}, {"key_secret", "s"}],
          do: Settings.update_setting("billing_razorpay_" <> key, value)

      Application.put_env(:phoenix_kit_billing, :razorpay_req_options,
        plug: {Req.Test, __MODULE__}
      )

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_billing, :razorpay_req_options)
        Settings.update_setting("billing_razorpay_enabled", "false")
      end)
    end

    # The recurring endpoint answers `razorpay_payment_id`; a payment entity has `id`.
    for key <- ["razorpay_payment_id", "id"] do
      test "is not reported as a second payment by its own webhook (#{key})", %{admin: admin} do
        subscription = subscription!("razorpay")

        stub(fn
          %{request_path: "/v1/orders"} = conn ->
            Req.Test.json(conn, %{"id" => "order_1", "amount" => 500, "currency" => "EUR"})

          conn ->
            Req.Test.json(conn, %{unquote(key) => "pay_1"})
        end)

        capture_log(fn -> assert {:ok, %Subscription{}} = renew(subscription) end)
        invoice = period_invoice(subscription)
        assert invoice.status == "paid"
        assert [%{provider_transaction_id: "pay_1"}] = ledger(invoice)

        {:ok, event} =
          Providers.handle_webhook_event(:razorpay, %{
            "event" => "order.paid",
            "payload" => %{
              "order" => %{
                "entity" => %{
                  "id" => "order_1",
                  "amount_paid" => 500,
                  "currency" => "EUR",
                  "notes" => %{"invoice_uuid" => invoice.uuid}
                }
              },
              "payment" => %{"entity" => %{"id" => "pay_1"}}
            }
          })

        capture_log(fn ->
          assert {:ok, :already_paid} = WebhookProcessor.process(event)
        end)

        assert Invoice.unbooked_payments(Repo.reload!(invoice)) == []
        refute Enum.any?(texts(admin), &(&1 =~ "Second payment"))
      end
    end

    test "a refused card goes to dunning: no money moved", %{admin: admin} do
      subscription = subscription!("razorpay")

      razorpay_error(400, %{
        "code" => "BAD_REQUEST_ERROR",
        "reason" => "payment_failed",
        "description" => "Your payment was declined by the bank"
      })

      capture_log(fn -> assert {:ok, %Subscription{status: "past_due"}} = renew(subscription) end)

      assert [_job] = dunning_jobs()
      assert Invoice.payment_uncertain(period_invoice(subscription)) == nil
      # The admins are told, without the provider's own words.
      assert Enum.any?(texts(admin), &(&1 =~ "see the payment provider for the reason"))
      refute Enum.any?(texts(admin), &(&1 =~ "declined by the bank"))
    end

    for {status, code, reason} <- [
          {502, "GATEWAY_ERROR", "gateway_technical_error"},
          {400, "GATEWAY_ERROR", "payment_failed"},
          {400, "BAD_REQUEST_ERROR", "payment_timed_out"}
        ] do
      test "#{status} #{code} #{reason} may have gone through" do
        subscription = subscription!("razorpay")

        razorpay_error(unquote(status), %{
          "code" => unquote(code),
          "reason" => unquote(reason),
          "description" => "No answer from the bank"
        })

        capture_log(fn -> renew(subscription) end)

        assert dunning_jobs() == []

        assert %{"reason" => flagged} = Invoice.payment_uncertain(period_invoice(subscription))
        assert flagged =~ "No answer from the bank"
      end
    end

    test "an order that could not be created charged nothing" do
      subscription = subscription!("razorpay")
      stub(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn -> renew(subscription) end)

      assert [_job] = dunning_jobs()
      assert Invoice.payment_uncertain(period_invoice(subscription)) == nil
    end

    test "booked before its row held the payment id is recognised too" do
      invoice = sent_invoice!()

      {:ok, _} =
        Billing.record_payment(
          invoice,
          %{
            amount: Decimal.new("100.00"),
            payment_method: "razorpay",
            provider_data: %{"id" => "pay_old"}
          },
          nil
        )

      event = %{
        event_id: "evt_old",
        provider: :razorpay,
        type: "payment.succeeded",
        data: %{
          invoice_uuid: invoice.uuid,
          charge_id: "pay_old",
          amount: 10_000,
          currency: "EUR"
        }
      }

      capture_log(fn -> assert {:ok, :already_paid} = WebhookProcessor.process(event) end)
      assert Invoice.unbooked_payments(Repo.reload!(invoice)) == []
    end
  end

  describe "a first charge on Razorpay" do
    setup do
      for {key, value} <- [{"enabled", "true"}, {"key_id", "rzp"}, {"key_secret", "s"}],
          do: Settings.update_setting("billing_razorpay_" <> key, value)

      Application.put_env(:phoenix_kit_billing, :razorpay_req_options,
        plug: {Req.Test, __MODULE__}
      )

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_billing, :razorpay_req_options)
        Settings.update_setting("billing_razorpay_enabled", "false")
      end)
    end

    test "a refused card ends the subscription, as a refusal does on every other provider" do
      {user, type, method} = signup_params!("razorpay")

      razorpay_error(400, %{
        "code" => "BAD_REQUEST_ERROR",
        "reason" => "payment_failed",
        "description" => "Your payment was declined by the bank"
      })

      capture_log(fn ->
        assert {:error, {:not_charged, message}} =
                 Billing.create_subscription(user.uuid, %{
                   subscription_type_uuid: type.uuid,
                   payment_method_uuid: method.uuid,
                   trial_days: 0
                 })

        assert message =~ "declined by the bank"
      end)

      subscription = Repo.one!(from(s in Subscription, where: s.user_uuid == ^user.uuid))
      assert subscription.status == "cancelled"
      assert period_invoice(subscription).status == "void"
      assert dunning_jobs() == []
    end

    test "an order that could not be created leaves the subscription past due for dunning" do
      {user, type, method} = signup_params!("razorpay")
      stub(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn ->
        assert {:error, {:first_charge_retrying, {:charge_not_attempted, _reason}}} =
                 Billing.create_subscription(user.uuid, %{
                   subscription_type_uuid: type.uuid,
                   payment_method_uuid: method.uuid,
                   trial_days: 0
                 })
      end)

      subscription = Repo.one!(from(s in Subscription, where: s.user_uuid == ^user.uuid))
      assert subscription.status == "past_due"
      assert [_job] = dunning_jobs()
      assert Invoice.payment_uncertain(period_invoice(subscription)) == nil
    end
  end

  describe "SubscriptionCharge.uncertain?/2" do
    test "only on providers without idempotency keys, and never for a refusal" do
      assert SubscriptionCharge.uncertain?("everypay", %Req.TransportError{reason: :timeout})
      assert SubscriptionCharge.uncertain?("paypal", {:unexpected_state, "x"})
      refute SubscriptionCharge.uncertain?("stripe", %Req.TransportError{reason: :timeout})
      refute SubscriptionCharge.uncertain?("everypay", :card_declined)
      refute SubscriptionCharge.uncertain?("everypay", :not_configured)
      refute SubscriptionCharge.uncertain?("paypal", :authentication_failed)
      refute SubscriptionCharge.uncertain?("razorpay", {:not_charged, "Declined"})
      refute SubscriptionCharge.uncertain?("razorpay", {:charge_not_attempted, :request_failed})
    end
  end

  describe "SubscriptionCharge.refusal?/1" do
    test "a provider's not-charged answer is a refusal; a charge never attempted is not" do
      assert SubscriptionCharge.refusal?({:not_charged, "Declined"})
      assert SubscriptionCharge.refusal?(:card_declined)
      refute SubscriptionCharge.refusal?({:charge_not_attempted, :request_failed})
      refute SubscriptionCharge.refusal?(:request_failed)
    end
  end

  describe "the failed payment notification" do
    alias PhoenixKitBilling.Notifications, as: BillingNotifications

    test "names a reply's codes and none of its text", %{admin: admin} do
      invoice = sent_invoice!()

      reply = %{
        "code" => "processing_error",
        "message" => "Card of Jané Doe, jane@example.com, was refused"
      }

      for reason <- [reply, {:not_charged, reply}, reply["message"], :card_declined] do
        assert :ok = BillingNotifications.payment_failed(invoice, reason)
      end

      sent = Enum.filter(texts(admin), &(&1 =~ "Payment failed for #{invoice.invoice_number}"))

      assert length(sent) == 4
      refute Enum.any?(sent, &(&1 =~ ~r/Doe|jane@|refused/))
      assert Enum.count(sent, &(&1 =~ "code processing_error")) == 2
      assert Enum.count(sent, &(&1 =~ "see the payment provider for the reason")) == 1
      assert Enum.count(sent, &String.ends_with?(&1, ": card_declined")) == 1
    end
  end
end
