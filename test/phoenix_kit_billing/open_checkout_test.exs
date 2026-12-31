defmodule PhoenixKitBilling.OpenCheckoutTest do
  @moduledoc """
  An invoice with an open hosted checkout can be paid through it for as long as the
  session lives. Every path that takes money for the invoice another way, or holds a
  payment on it, closes that session: a charge closes it before the provider is asked,
  a record made after the fact closes it afterwards. Otherwise the customer pays a
  second time.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.CheckoutClosing
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription, WebhookProcessor}
  alias PhoenixKitBilling.Providers
  alias PhoenixKitBilling.Providers.Types.CheckoutSession
  alias PhoenixKitBilling.Web.InvoiceDetail.Helpers

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  @everypay ~w(enabled api_username api_secret account_name)

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Notifications.enable_system()
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_tax_enabled", "false")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")

    for {field, value} <- Enum.zip(@everypay, ~w(true test secret EUR3D1)) do
      Settings.update_setting("billing_everypay_" <> field, value)
    end

    for key <- [:stripe_req_options, :everypay_req_options] do
      Application.put_env(:phoenix_kit_billing, key, plug: {Req.Test, __MODULE__})
    end

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Application.delete_env(:phoenix_kit_billing, :everypay_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
      Settings.update_setting("billing_everypay_enabled", "false")
    end)

    # The first user is the Owner: the admin alerts have an audience.
    %{admin: fixture_user()}
  end

  # -- the provider ---------------------------------------------------------------

  # `expire` answers the request that closes a session; `GET` of the session answers
  # `status`. A charge succeeds. Every request is reported to the test.
  defp stripe(expire: expire) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:request, conn.method, conn.request_path, Repo.in_transaction?()})
      answer(conn, expire)
    end)
  end

  defp answer(%{method: "POST", request_path: "/v1/payment_intents"} = conn, _expire) do
    Req.Test.json(conn, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
  end

  defp answer(%{method: "POST", request_path: "/v1/checkout/sessions"} = conn, _expire) do
    Req.Test.json(conn, %{
      "id" => "cs_new",
      "url" => "https://checkout.stripe.test/cs_new",
      "expires_at" => System.os_time(:second) + 3600
    })
  end

  # One answer per session.
  defp answer(%{request_path: "/v1/checkout/sessions/" <> rest} = conn, %{} = by_id),
    do: answer(conn, Map.fetch!(by_id, String.replace_suffix(rest, "/expire", "")))

  # Expired by itself, unpaid: only an open session can be expired.
  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, :expired) do
    if conn.method == "POST" do
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{"error" => %{"message" => "not in an expirable state"}})
    else
      Req.Test.json(conn, %{"status" => "expired"})
    end
  end

  # Unknown to the account the keys name.
  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, :gone) do
    conn
    |> Plug.Conn.put_status(404)
    |> Req.Test.json(%{"error" => %{"code" => "resource_missing"}})
  end

  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, :closed) do
    Req.Test.json(conn, %{"status" => "expired"})
  end

  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, :completed) do
    if conn.method == "POST" do
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{"error" => %{"message" => "not in an expirable state"}})
    else
      Req.Test.json(conn, %{"status" => "complete"})
    end
  end

  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, :down) do
    Req.Test.transport_error(conn, :timeout)
  end

  defp answer(%{request_path: "/v1/checkout/sessions/" <> _}, :raises), do: raise("zebra")

  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, :error500) do
    conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => %{"type" => "api_error"}})
  end

  defp answer(%{request_path: "/v1/checkout/sessions/" <> _} = conn, {:slow, milliseconds}) do
    Process.sleep(milliseconds)
    Req.Test.transport_error(conn, :timeout)
  end

  defp requests(acc \\ []) do
    receive do
      {:request, method, path, in_transaction?} ->
        requests(acc ++ [{method, path, in_transaction?}])
    after
      0 -> acc
    end
  end

  defp paths, do: Enum.map(requests(), fn {method, path, _} -> "#{method} #{path}" end)

  defp charged?(paths), do: "POST /v1/payment_intents" in paths

  # -- records ----------------------------------------------------------------------

  defp with_session(invoice, id, provider \\ :stripe, expires_in \\ 3600) do
    :ok = record_session(invoice, id, provider, expires_in)
    Repo.get!(Invoice, invoice.uuid)
  end

  defp record_session(invoice, id, provider \\ :stripe, expires_in \\ 3600) do
    session = %CheckoutSession{
      id: id,
      url: "https://checkout.test/#{id}",
      provider: provider,
      expires_at: expires_in && DateTime.add(DateTime.utc_now(), expires_in)
    }

    Billing.record_checkout_session(invoice, provider, session)
  end

  # A new session is refused while a charge is under way. This puts one on record all
  # the same: the charge looks again before it asks for money.
  defp slip_in(invoice, id, expires_in \\ 3600) do
    stored = Repo.get!(Invoice, invoice.uuid)
    {mark, metadata} = Map.pop(stored.metadata, "payment_uncertain")
    stored = stored |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
    stored = with_session(stored, id, :stripe, expires_in)

    stored
    |> Ecto.Changeset.change(metadata: Map.put(stored.metadata, "payment_uncertain", mark))
    |> Repo.update!()
  end

  defp stored(%Invoice{uuid: uuid}), do: Repo.get!(Invoice, uuid)
  defp stored(%Subscription{uuid: uuid}), do: Repo.get!(Subscription, uuid)

  defp checkout(invoice), do: stored(invoice).metadata["checkout"]

  defp sent_invoice!(total \\ "100.00") do
    {:ok, invoice} =
      Billing.create_invoice(fixture_user(), %{total: Decimal.new(total), currency: "EUR"})

    {:ok, invoice} = invoice |> Invoice.status_changeset("sent") |> Repo.update()
    invoice
  end

  defp plan! do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    type
  end

  defp card!(user, provider) do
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

    method
  end

  # Past its trial-free period end within the hour: due to be charged.
  defp due!(provider \\ "stripe") do
    type = plan!()
    user = fixture_user()
    method = provider && card!(user, provider)

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        payment_method_uuid: method && method.uuid,
        trial_days: 30
      })

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
    |> Repo.update!()
  end

  # The invoice of the current period, made before any charge ran: as after a decline,
  # or a charge the daily run made and lost.
  defp period_invoice!(%Subscription{} = subscription) do
    {:ok, invoice} =
      Billing.create_invoice(subscription.user_uuid, %{
        subscription_uuid: subscription.uuid,
        currency: "EUR",
        status: "sent",
        due_date: Date.utc_today(),
        total: subscription.price,
        metadata: %{
          "period_end" => DateTime.to_iso8601(subscription.current_period_end),
          "interval" => "month",
          "interval_count" => 1
        }
      })

    invoice
  end

  defp renew(subscription) do
    SubscriptionRenewalWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp past_due!(subscription) do
    {:ok, _} = SubscriptionCharge.mark_past_due(subscription)
    stored(subscription)
  end

  defp dun(subscription) do
    current = stored(subscription)

    perform_job(SubscriptionDunningWorker, %{
      subscription_uuid: current.uuid,
      period_end: DateTime.to_iso8601(current.current_period_end)
    })
  end

  defp dunning_queued, do: all_enqueued(worker: SubscriptionDunningWorker)

  # -- a charge closes the session first ------------------------------------------

  describe "a scheduled charge" do
    test "closes the open session, outside any lock, before the provider is asked" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_open")
      stripe(expire: :closed)

      assert {:ok, %Subscription{status: "active"}} = renew(subscription)

      assert [
               {"POST", "/v1/checkout/sessions/cs_open/expire", false},
               {"POST", "/v1/payment_intents", _}
             ] = requests()

      assert stored(invoice).status == "paid"
      assert is_binary(checkout(invoice)["closed_at"])
    end

    test "charges nothing while the session cannot be closed, and leaves no charge mark" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_down")
      stripe(expire: :down)

      log = capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      refute charged?(paths())
      assert stored(invoice).status == "sent"
      assert Invoice.payment_uncertain(stored(invoice)) == nil
      assert stored(subscription).status == "active"
      assert stored(subscription).renewal_attempts == 0
      assert checkout(invoice)["close_failed_at"]
      assert log =~ "could not be closed"
      assert log =~ invoice.invoice_number
    end

    test "charges nothing when the customer paid through the session, and asks an admin" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      refute charged?(paths())
      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
      assert stored(subscription).status == "past_due"
      assert dunning_queued() == []
    end

    test "never charges a completed session's invoice, however long the webhook takes" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done", :stripe, 3600)
      stripe(expire: :completed)

      capture_log(fn -> renew(subscription) end)
      requests()

      # The session's own expiry passes and no webhook came.
      current = stored(invoice)

      metadata =
        put_in(
          current.metadata,
          ["checkout", "expires_at"],
          DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
        )

      current |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
      stripe(expire: :closed)

      assert {:ok, :payment_uncertain} = dun(subscription)
      assert paths() == []
      assert stored(invoice).status == "sent"
      assert stored(subscription).status == "past_due"
    end

    test "the webhook of the completed session settles it and moves the period on" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)
      capture_log(fn -> renew(subscription) end)

      assert {:ok, %Invoice{status: "paid"}} =
               WebhookProcessor.process(checkout_completed(invoice, "cs_done"))

      assert Invoice.payment_uncertain(stored(invoice)) == nil
      assert checkout(invoice)["closed_at"]
      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      refute charged?(paths())
    end

    test "the provider reporting the delayed payment failed lets it be charged again" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)
      capture_log(fn -> renew(subscription) end)
      assert Invoice.payment_uncertain(stored(invoice))

      capture_log(fn ->
        WebhookProcessor.process(%{
          event_id: "evt_#{System.unique_integer([:positive])}",
          provider: :stripe,
          type: "payment.failed",
          data: %{
            invoice_uuid: invoice.uuid,
            session_id: "cs_done",
            error_code: "async_payment_failed"
          }
        })
      end)

      assert Invoice.payment_uncertain(stored(invoice)) == nil
      assert_enqueued(worker: SubscriptionDunningWorker)
    end

    test "a failed attempt that names no session leaves the wait in place" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)
      capture_log(fn -> renew(subscription) end)

      capture_log(fn ->
        WebhookProcessor.process(%{
          event_id: "evt_#{System.unique_integer([:positive])}",
          provider: :stripe,
          type: "payment.failed",
          data: %{invoice_uuid: invoice.uuid, error_code: "card_declined"}
        })
      end)

      assert Invoice.payment_uncertain(stored(invoice))
    end

    test "a payment of that session held for review replaces the wait for it" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)
      capture_log(fn -> renew(subscription) end)

      capture_log(fn ->
        WebhookProcessor.process(%{
          checkout_completed(invoice, "cs_done")
          | data: %{checkout_completed(invoice, "cs_done").data | currency: "usd"}
        })
      end)

      assert [%{"reason" => "currency_mismatch"}] =
               Invoice.open_unbooked_payments(stored(invoice))

      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end

    test "an admin who finds no payment clears it, and the retry charges without asking again" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)
      capture_log(fn -> renew(subscription) end)
      requests()

      assert {:ok, _} = Billing.confirm_no_payment_taken(stored(invoice))
      stripe(expire: :completed)

      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert paths() == ["POST /v1/payment_intents"]
    end

    test "closes a session opened while it was closing the first one" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_first")
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:request, conn.method, conn.request_path, Repo.in_transaction?()})

        if conn.request_path =~ "cs_first" and Process.get(:reopened) != true do
          Process.put(:reopened, true)

          {:error, :payment_under_review} = record_session(invoice, "cs_second")
          slip_in(invoice, "cs_second")
        end

        answer(conn, :closed)
      end)

      assert {:ok, %Subscription{status: "active"}} = renew(subscription)

      sent = paths()
      expire_second = Enum.find_index(sent, &(&1 =~ "cs_second/expire"))
      charge = Enum.find_index(sent, &(&1 == "POST /v1/payment_intents"))
      assert expire_second && charge && expire_second < charge
    end

    test "asks about a session recorded meanwhile that has expired already" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_first")
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:request, conn.method, conn.request_path, Repo.in_transaction?()})

        if conn.request_path =~ "cs_first" and Process.get(:reopened) != true do
          Process.put(:reopened, true)
          slip_in(invoice, "cs_second", -60)
        end

        answer(conn, %{"cs_first" => :closed, "cs_second" => :completed})
      end)

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      refute charged?(paths())
      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "with no card it leaves the customer's session alone" do
      subscription = due!(nil)
      invoice = subscription |> period_invoice!() |> with_session("cs_pay_by_link")
      stripe(expire: :closed)

      capture_log(fn ->
        renew(subscription)
        dun(subscription)
      end)

      assert paths() == []
      refute checkout(invoice)["closed_at"]
    end

    test "a provider that cannot close sessions charges as before" do
      subscription = due!("everypay")

      invoice =
        subscription |> period_invoice!() |> with_session("ep_session", :everypay, nil)

      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:request, conn.method, conn.request_path, false})

        Req.Test.json(conn, %{"payment_state" => "settled", "payment_reference" => "ep_ref_1"})
      end)

      assert {:ok, %Subscription{status: "active"}} = renew(subscription)
      assert length(requests()) == 1
      assert stored(invoice).status == "paid"
    end
  end

  # -- past its expiry --------------------------------------------------------------

  @day 86_400

  # The recorded session, current or an earlier one, with its times moved.
  defp set_checkout(invoice, session_id, changes) do
    current = stored(invoice)

    change = fn
      %{"provider_session_id" => ^session_id} = record -> Map.merge(record, changes)
      record -> record
    end

    checkout = change.(current.metadata["checkout"])

    checkout =
      case checkout do
        %{"earlier" => earlier} -> Map.put(checkout, "earlier", Enum.map(earlier, change))
        _ -> checkout
      end

    current
    |> Ecto.Changeset.change(metadata: Map.put(current.metadata, "checkout", checkout))
    |> Repo.update!()
  end

  defp ago(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()

  defp billed_past_session(expired_for) do
    subscription = due!()
    invoice = subscription |> period_invoice!() |> with_session("cs_past", :stripe, -expired_for)
    {subscription, invoice}
  end

  # The retry queued when the wait ends runs within the hour in which the job that
  # flagged the invoice finished, and a finished job must not hold the next day's place.
  describe "the retry after a wait ended" do
    defp declines do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_status(402)
        |> Req.Test.json(%{"error" => %{"type" => "card_error", "code" => "card_declined"}})
      end)
    end

    defp queue_retry!(subscription, opts \\ []) do
      {:ok, _} =
        %{
          subscription_uuid: subscription.uuid,
          period_end: DateTime.to_iso8601(subscription.current_period_end)
        }
        |> SubscriptionDunningWorker.new(opts)
        |> Oban.insert()
    end

    defp run_queued, do: capture_log(fn -> Oban.drain_queue(queue: :billing) end)

    test "declined soon after the run that flagged, queues the next day, once" do
      {subscription, invoice} = billed_past_session(4 * @day)
      subscription = past_due!(subscription)
      stripe(expire: :down)

      queue_retry!(subscription)
      run_queued()
      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
      assert dunning_queued() == []

      counted = stored(subscription).renewal_attempts
      expired_event(invoice, "cs_past")
      declines()
      run_queued()

      assert stored(subscription).renewal_attempts == counted + 1
      assert [%{state: "scheduled"}] = dunning_queued()

      # Another retry run while that one waits adds none beside it.
      queue_retry!(subscription, unique: [states: [:available]])
      run_queued()

      assert stored(subscription).renewal_attempts == counted + 2
      assert [%{state: "scheduled"}] = dunning_queued()
    end

    test "leaves the next day to a retry that has been waiting for more than an hour" do
      subscription = past_due!(due!())
      declines()
      queue_retry!(subscription, schedule_in: 86_400)
      Repo.query!("update oban_jobs set inserted_at = inserted_at - interval '2 hours'")

      queue_retry!(subscription, unique: [states: [:available]])
      run_queued()

      assert [%{state: "scheduled"}] = dunning_queued()
    end
  end

  # A run that claims an invoice under a flag marks nothing. Should the flag go before
  # the charge's transaction, the card is not asked with no mark on the invoice.
  describe "a flag lifted between a run's two steps" do
    # Stripe says nothing about a session four days past its expiry: the customer's
    # click flags the invoice, and the subscription stays active and due.
    defp flagged_by_click(card) do
      subscription = due!(card)
      invoice = subscription |> period_invoice!() |> with_session("cs_past", :stripe, -4 * @day)
      stripe(expire: :down)

      capture_log(fn ->
        assert {:error, :payment_under_review} =
                 Billing.create_checkout_session(stored(invoice), :stripe, success_url: "/s")
      end)

      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
      requests()
      {subscription, invoice}
    end

    # `trigger` runs where `due?` is looked at outside the two transactions.
    defp run_with_gap(subscription, trigger) do
      due? = fn _locked ->
        unless Repo.in_transaction?(), do: trigger.()
        true
      end

      SubscriptionCharge.run(stored(subscription),
        description: "Subscription renewal",
        due?: due?,
        declined: fn _locked, reason -> {:declined, reason} end
      )
    end

    # The node goes down past the request for the charge.
    defp charge_never_answered do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:request, conn.method, conn.request_path, Repo.in_transaction?()})
        raise "the node went down"
      end)
    end

    defp charge_path("stripe"), do: "POST /v1/payment_intents"
    defp charge_path("everypay"), do: "payments/mit"

    defp lift(:expired, invoice), do: expired_event(invoice, "cs_past")

    defp lift(:admin, invoice),
      do: {:ok, _} = Billing.confirm_no_payment_taken(stored(invoice))

    for card <- ["stripe", "everypay"], trigger <- [:expired, :admin] do
      test "#{trigger}, card at #{card}: nothing is asked until a run has marked the invoice" do
        {subscription, invoice} = flagged_by_click(unquote(card))

        assert {:ok, :skipped} =
                 run_with_gap(subscription, fn -> lift(unquote(trigger), invoice) end)

        assert flag(invoice) == nil
        assert paths() == []

        charge_never_answered()

        capture_log(fn ->
          assert_raise RuntimeError, fn -> renew(subscription) end
        end)

        assert [the_charge] = paths()
        assert the_charge =~ charge_path(unquote(card))
        assert %{"reason" => ":charge_started"} = flag(invoice)

        capture_log(fn -> renew(subscription) end)
        assert paths() == []
      end
    end
  end

  describe "a session past its expiry that billing never closed" do
    test "is still asked about, and never charged when it was paid" do
      {subscription, invoice} = billed_past_session(60)
      stripe(expire: :completed)

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      refute charged?(paths())
      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "that expired unpaid is closed, and the card charged" do
      {subscription, invoice} = billed_past_session(60)
      stripe(expire: :expired)

      assert {:ok, %Subscription{status: "active"}} = renew(subscription)

      assert paths() == [
               "POST /v1/checkout/sessions/cs_past/expire",
               "GET /v1/checkout/sessions/cs_past",
               "POST /v1/payment_intents"
             ]

      assert checkout(invoice)["closed_at"]
    end

    test "is waited for while the provider cannot say" do
      {subscription, invoice} = billed_past_session(60)
      stripe(expire: :down)

      capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      refute charged?(paths())
      assert Invoice.payment_uncertain(stored(invoice)) == nil
      assert stored(subscription).status == "active"
    end

    test "three days after its expiry goes to an admin, who can let it be charged", %{
      admin: admin
    } do
      {subscription, invoice} = billed_past_session(4 * @day)
      stripe(expire: :down)

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      refute charged?(paths())
      assert %{"reason" => ":checkout_unanswered"} = Invoice.payment_uncertain(stored(invoice))
      assert stored(subscription).status == "past_due"
      {rows, _} = Notifications.list_for_user(admin.uuid)
      assert Enum.any?(rows, &(&1.metadata["notification_text"] =~ "could not be asked in time"))

      assert {:ok, :payment_uncertain} = dun(subscription)
      assert paths() == []

      {:ok, _} = Billing.confirm_no_payment_taken(stored(invoice))
      # Checked: it is not waited for again.
      assert checkout(invoice)["closed_reason"] == "checked"
      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert paths() == ["POST /v1/payment_intents"]
    end

    test "one of two unanswered sessions failing does not release the invoice" do
      {subscription, invoice} = billed_past_session(4 * @day)

      two_sessions(invoice, "cs_past", "cs_new")
      set_checkout(invoice, "cs_past", %{"expires_at" => ago(4 * @day)})
      set_checkout(invoice, "cs_new", %{"expires_at" => ago(4 * @day)})
      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_past", "payment_failed")
      assert Invoice.payment_uncertain(stored(invoice))

      :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_new", "payment_failed")
      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end

    # Other keys or another account: waiting proves nothing about the old session.
    test "that the provider does not know is waited for, then left to an admin" do
      {subscription, invoice} = billed_past_session(60)
      stripe(expire: :gone)

      capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      set_checkout(invoice, "cs_past", %{"expires_at" => ago(4 * @day)})

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)
      refute charged?(paths())
      assert %{"reason" => ":checkout_unanswered"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "with no expiry counts a day from when it was recorded" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_open", :stripe, nil)
      stripe(expire: :down)

      set_checkout(invoice, "cs_open", %{"created_at" => ago(3 * @day)})
      capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      set_checkout(invoice, "cs_open", %{"created_at" => ago(5 * @day)})
      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      refute charged?(paths())
    end
  end

  # -- a second link ----------------------------------------------------------------

  defp click(invoice) do
    Billing.create_checkout_session(stored(invoice), :stripe, success_url: "https://x.test/ok")
  end

  defp earlier_ids(invoice),
    do: Enum.map(checkout(invoice)["earlier"] || [], & &1["provider_session_id"])

  defp session(id) do
    %CheckoutSession{
      id: id,
      url: "https://checkout.test/#{id}",
      provider: :stripe,
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }
  end

  # Two sessions on record: a second one made while the provider could close neither.
  defp two_sessions(invoice, first, second) do
    invoice = with_session(invoice, first)
    stripe(expire: :down)

    capture_log(fn ->
      assert {:error, :payment_service_unanswered} =
               Billing.record_checkout_session(invoice, :stripe, session(second))
    end)

    requests()
    stored(invoice)
  end

  describe "a second link" do
    test "is not made when the first was paid through" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: %{"cs_a" => :completed})

      capture_log(fn -> assert {:error, :payment_under_review} = click(invoice) end)

      refute "POST /v1/checkout/sessions" in paths()
      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "closes the first before it is made, and keeps no record of it" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: %{"cs_a" => :closed})

      assert {:ok, _url} = click(invoice)

      assert paths() == ["POST /v1/checkout/sessions/cs_a/expire", "POST /v1/checkout/sessions"]
      assert checkout(invoice)["provider_session_id"] == "cs_new"
      assert earlier_ids(invoice) == []
    end

    test "is not made while the provider cannot say about the first: that one is handed out" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: :down)

      capture_log(fn -> assert {:ok, "https://checkout.test/cs_a"} = click(invoice) end)

      refute "POST /v1/checkout/sessions" in paths()
      assert checkout(invoice)["provider_session_id"] == "cs_a"
      assert earlier_ids(invoice) == []
    end

    test "is refused while the provider cannot say about one past its expiry" do
      invoice = sent_invoice!() |> with_session("cs_a", :stripe, -60)
      stripe(expire: :down)

      capture_log(fn -> assert {:error, :payment_service_unanswered} = click(invoice) end)

      refute "POST /v1/checkout/sessions" in paths()
      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end

    test "three days past the expiry with no answer goes to an admin", %{admin: admin} do
      invoice = sent_invoice!() |> with_session("cs_a", :stripe, -4 * @day)
      stripe(expire: :down)

      capture_log(fn -> assert {:error, :payment_under_review} = click(invoice) end)

      refute "POST /v1/checkout/sessions" in paths()
      assert %{"reason" => ":checkout_unanswered"} = Invoice.payment_uncertain(stored(invoice))
      {rows, _} = Notifications.list_for_user(admin.uuid)
      assert Enum.any?(rows, &(&1.metadata["notification_text"] =~ "could not be asked in time"))
    end

    test "made at the same time as another the provider cannot close is not handed out" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: :down)

      capture_log(fn ->
        assert {:error, :payment_service_unanswered} =
                 Billing.record_checkout_session(stored(invoice), :stripe, session("cs_b"))
      end)

      asked = paths()
      assert "POST /v1/checkout/sessions/cs_b/expire" in asked
      assert earlier_ids(invoice) == ["cs_a"]
    end

    test "replaced before its own closing began leaves the newer one open" do
      invoice = sent_invoice!() |> two_sessions("cs_a", "cs_b")
      stripe(expire: :closed)

      assert :ok = CheckoutClosing.after_new_session(invoice, "cs_a", %{})

      assert paths() == []
      refute checkout(invoice)["closed_at"]
    end

    test "a charge asks about every session on record" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> two_sessions("cs_a", "cs_b")
      stripe(expire: %{"cs_a" => :completed, "cs_b" => :closed})
      past_due!(subscription)

      capture_log(fn -> assert {:ok, :payment_uncertain} = dun(subscription) end)

      asked = paths()
      refute charged?(asked)
      assert "POST /v1/checkout/sessions/cs_a/expire" in asked
      assert "POST /v1/checkout/sessions/cs_b/expire" in asked
      assert checkout(invoice)["closed_at"]
    end

    test "whose first is found paid once it is recorded is closed, and not handed out" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: %{"cs_a" => :completed, "cs_b" => :closed})

      session = %CheckoutSession{
        id: "cs_b",
        url: "https://checkout.test/cs_b",
        provider: :stripe,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      }

      capture_log(fn ->
        assert {:error, :payment_under_review} =
                 Billing.record_checkout_session(stored(invoice), :stripe, session)
      end)

      assert "POST /v1/checkout/sessions/cs_b/expire" in paths()
      assert checkout(invoice)["closed_at"]
      assert Invoice.payment_uncertain(stored(invoice))
    end

    test "an earlier session that could not be closed after money came in is shown" do
      invoice = sent_invoice!() |> two_sessions("cs_a", "cs_new")
      stripe(expire: %{"cs_a" => :down, "cs_new" => :closed})

      capture_log(fn ->
        {:ok, _} =
          Billing.record_payment(
            stored(invoice),
            %{amount: "100.00", payment_method: "bank"},
            nil
          )
      end)

      assert Helpers.unclosed_checkout_provider(stored(invoice)) == "stripe"
    end

    test "money recorded past an unanswered session's expiry raises no alarm" do
      invoice = sent_invoice!() |> with_session("cs_past", :stripe, -60)
      stripe(expire: :down)

      log =
        capture_log(fn ->
          {:ok, _} =
            Billing.record_payment(invoice, %{amount: "100.00", payment_method: "bank"}, nil)
        end)

      assert log =~ "no answer about its expired stripe checkout session cs_past"
      refute checkout(invoice)["close_failed_at"]
    end

    test "money recorded another way closes every session still recorded" do
      invoice = sent_invoice!() |> two_sessions("cs_a", "cs_new")
      stripe(expire: %{"cs_a" => :closed, "cs_new" => :closed})

      {:ok, _} =
        Billing.record_payment(stored(invoice), %{amount: "100.00", payment_method: "bank"}, nil)

      asked = paths()
      assert "POST /v1/checkout/sessions/cs_a/expire" in asked
      assert "POST /v1/checkout/sessions/cs_new/expire" in asked
    end

    test "an earlier session's own event closes its record" do
      invoice = sent_invoice!() |> two_sessions("cs_a", "cs_new")

      :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_a", "expired")

      assert [%{"closed_reason" => "expired"}] = checkout(invoice)["earlier"]
      refute checkout(invoice)["closed_at"]
    end
  end

  # -- the end of dunning -----------------------------------------------------------

  # Past due at the cap (`:cap`) or past its grace period (`:grace`), with a session.
  defp at_the_end(which) do
    subscription = due!()
    invoice = subscription |> period_invoice!() |> with_session("cs_end")
    subscription = past_due!(subscription)

    change =
      case which do
        :cap ->
          %{renewal_attempts: 3}

        :grace ->
          %{
            grace_period_end:
              DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
          }
      end

    subscription |> Ecto.Changeset.change(change) |> Repo.update!()
    {subscription, invoice}
  end

  describe "the end of dunning" do
    for which <- [:cap, :grace] do
      test "#{which}: a session paid and unreported flags the invoice instead" do
        {subscription, invoice} = at_the_end(unquote(which))
        stripe(expire: :completed)

        capture_log(fn -> assert {:ok, :payment_uncertain} = dun(subscription) end)

        assert stored(subscription).status == "past_due"
        assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
      end

      test "#{which}: no answer about the session flags the invoice instead" do
        {subscription, invoice} = at_the_end(unquote(which))
        stripe(expire: :down)

        capture_log(fn -> assert {:ok, :payment_uncertain} = dun(subscription) end)

        assert stored(subscription).status == "past_due"
        assert %{"reason" => ":checkout_unanswered"} = Invoice.payment_uncertain(stored(invoice))
        refute charged?(paths())
      end

      test "#{which}: a session that can be closed is, and the subscription ends" do
        {subscription, invoice} = at_the_end(unquote(which))
        stripe(expire: :closed)

        capture_log(fn -> dun(subscription) end)

        assert stored(subscription).status == "cancelled"
        assert checkout(invoice)["closed_at"]
      end

      # "No payment was taken" says nothing about a link that can still be paid.
      test "#{which}: a link that can still be paid is closed when the admin answers" do
        {subscription, invoice} = at_the_end(unquote(which))
        stripe(expire: :down)
        capture_log(fn -> dun(subscription) end)

        refute checkout(invoice)["closed_at"]

        stripe(expire: :closed)
        paths()
        assert {:ok, _} = Billing.confirm_no_payment_taken(stored(invoice))

        assert "POST /v1/checkout/sessions/cs_end/expire" in paths()
        assert checkout(invoice)["closed_at"]

        capture_log(fn -> dun(subscription) end)
        assert stored(subscription).status == "cancelled"
      end

      # The card would be charged while the customer can still pay through the page.
      test "#{which}: the admin is not believed while the live link cannot be closed" do
        {subscription, invoice} = at_the_end(unquote(which))
        stripe(expire: :down)
        capture_log(fn -> dun(subscription) end)
        {:ok, until, _} = DateTime.from_iso8601(checkout(invoice)["expires_at"])

        capture_log(fn ->
          assert {:error, {:checkout_still_open, ^until}} =
                   Billing.confirm_no_payment_taken(stored(invoice))
        end)

        assert Invoice.payment_uncertain(stored(invoice))
        refute checkout(invoice)["closed_at"]
        assert Errors.message({:checkout_still_open, until}) =~ "still open until"

        # Past its expiry it takes no more money: believed without the provider.
        set_checkout(invoice, "cs_end", %{"expires_at" => ago(10)})
        paths()

        assert {:ok, _} = Billing.confirm_no_payment_taken(stored(invoice))
        assert paths() == []
        assert checkout(invoice)["closed_reason"] == "checked"
        assert Invoice.payment_uncertain(stored(invoice)) == nil
      end

      test "#{which}: a link with no expiry is taken to live a day from when it was recorded" do
        {subscription, invoice} = at_the_end(unquote(which))
        set_checkout(invoice, "cs_end", %{"expires_at" => nil, "created_at" => ago(@day - 3600)})
        stripe(expire: :down)
        capture_log(fn -> dun(subscription) end)

        capture_log(fn ->
          assert {:error, {:checkout_still_open, _}} =
                   Billing.confirm_no_payment_taken(stored(invoice))
        end)

        set_checkout(invoice, "cs_end", %{"created_at" => ago(@day + 60)})

        assert {:ok, _} = Billing.confirm_no_payment_taken(stored(invoice))
        assert Invoice.payment_uncertain(stored(invoice)) == nil
      end

      test "#{which}: completed after all when the admin answers, it is flagged again" do
        {subscription, invoice} = at_the_end(unquote(which))
        stripe(expire: :down)
        capture_log(fn -> dun(subscription) end)

        stripe(expire: :completed)
        capture_log(fn -> Billing.confirm_no_payment_taken(stored(invoice)) end)

        assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
      end
    end
  end

  # -- a void of every session ------------------------------------------------------

  describe "void_invoice/3 asks about every session on record" do
    test "past its expiry too, and is refused when one was paid" do
      invoice = sent_invoice!() |> with_session("cs_past", :stripe, -60)
      stripe(expire: :completed)

      assert {:error, :checkout_completed} = Billing.void_invoice(stored(invoice))
      assert stored(invoice).status == "sent"
    end

    test "a paid session flags the invoice, and an admin can void it anyway" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: :completed)

      assert {:error, :checkout_completed} = Billing.void_invoice(stored(invoice))

      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
      assert checkout(invoice)["closed_reason"] == "completed"
      assert {:error, :payment_under_review} = Billing.void_invoice(stored(invoice))

      assert {:ok, %Invoice{status: "void"}} =
               Billing.void_invoice(stored(invoice), "checked", void_under_review: true)
    end

    test "closes them all" do
      invoice = sent_invoice!() |> two_sessions("cs_a", "cs_b")
      stripe(expire: :closed)

      assert {:ok, %Invoice{status: "void"}} = Billing.void_invoice(stored(invoice))

      assert checkout(invoice)["closed_reason"] == "voided"
      assert [%{"closed_reason" => "voided"}] = checkout(invoice)["earlier"]
    end

    test "is refused while one past its expiry cannot be asked about" do
      invoice = sent_invoice!() |> with_session("cs_past", :stripe, -60)
      stripe(expire: :down)

      capture_log(fn ->
        assert {:error, {:checkout_not_closed, _}} = Billing.void_invoice(stored(invoice))
      end)
    end

    test "three days past goes to an admin, who can void it anyway" do
      invoice = sent_invoice!() |> with_session("cs_past", :stripe, -4 * @day)
      stripe(expire: :down)

      capture_log(fn ->
        assert {:error, :payment_under_review} = Billing.void_invoice(stored(invoice))
      end)

      assert %{"reason" => ":checkout_unanswered"} = Invoice.payment_uncertain(stored(invoice))

      assert {:ok, %Invoice{status: "void"}} =
               Billing.void_invoice(stored(invoice), "checked", void_under_review: true)
    end

    test "a refund that voids keeps its record, and marks a paid session for an admin", %{
      admin: admin
    } do
      invoice = sent_invoice!() |> with_session("cs_past", :stripe, -60)
      stripe(expire: :down)

      capture_log(fn ->
        {:ok, _} =
          Billing.record_payment(invoice, %{amount: "40.00", payment_method: "bank"}, nil)
      end)

      stripe(expire: :completed)

      capture_log(fn ->
        assert {:ok, _} =
                 Billing.record_refund(
                   stored(invoice),
                   %{amount: Decimal.new("40.00"), payment_method: "bank", description: "r"},
                   nil
                 )
      end)

      assert stored(invoice).status == "void"
      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
      assert checkout(invoice)["closed_reason"] == "completed"
      assert told?(admin, "was paid through")
    end
  end

  # -- a dunning retry --------------------------------------------------------------

  describe "a void refused after one of its sessions was closed" do
    # The page a customer is sent back to is the one handed out last: here `cs_live`,
    # which the provider confirms closed. What it says about `cs_old` refuses the void.
    defp refused_void(old_answer, old_expires_in \\ 3600, opts \\ []) do
      invoice = sent_invoice!()
      two_sessions(invoice, "cs_old", "cs_live")

      set_checkout(invoice, "cs_old", %{"expires_at" => ago(-old_expires_in)})
      stripe(expire: %{"cs_old" => old_answer, "cs_live" => :closed})

      {result, _log} = with_log(fn -> Billing.void_invoice(stored(invoice), "x", opts) end)
      {result, invoice}
    end

    defp assert_live_page_gone(invoice) do
      assert stored(invoice).status == "sent"
      assert %{"closed_reason" => "void_refused", "closed_at" => at} = checkout(invoice)
      assert is_binary(at)
      assert Billing.open_checkout(stored(invoice).metadata) == nil
    end

    defp old_record(invoice), do: hd(checkout(invoice)["earlier"])

    test "because another cannot be asked about" do
      {result, invoice} = refused_void(:down)

      assert {:error, {:checkout_not_closed, _}} = result
      assert_live_page_gone(invoice)
      assert old_record(invoice)["closed_at"] == nil
    end

    test "because another was paid through" do
      {result, invoice} = refused_void(:completed)

      assert {:error, :checkout_completed} = result
      assert_live_page_gone(invoice)
    end

    test "because another was not answered for in time" do
      {result, invoice} = refused_void(:down, -4 * @day)

      assert {:error, :payment_under_review} = result
      assert_live_page_gone(invoice)
    end

    test "under the row lock, by what arrived while it was being closed" do
      invoice = sent_invoice!() |> with_session("cs_live")

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "stripe", :charge_interrupted)
        Req.Test.json(conn, %{"status" => "expired"})
      end)

      capture_log(fn ->
        assert {:error, :payment_under_review} = Billing.void_invoice(stored(invoice), "x")
      end)

      assert_live_page_gone(invoice)
    end

    test "because sessions kept being opened while it closed them" do
      invoice = sent_invoice!() |> with_session("cs_0")

      Req.Test.stub(__MODULE__, fn conn ->
        opened = Process.get(:opened, 0) + 1
        Process.put(:opened, opened)
        current = stored(invoice)

        record = %{
          "provider" => "stripe",
          "provider_session_id" => "cs_#{opened}",
          "created_at" => ago(0),
          "expires_at" => ago(-3600)
        }

        current
        |> Ecto.Changeset.change(metadata: CheckoutClosing.replace(current.metadata, record))
        |> Repo.update!()

        Req.Test.json(conn, %{"status" => "expired"})
      end)

      capture_log(fn ->
        assert {:error, :checkout_reopened} = Billing.void_invoice(stored(invoice), "x")
      end)

      assert stored(invoice).status == "sent"
      records = CheckoutClosing.records(stored(invoice).metadata)
      first = Enum.find(records, &(&1["provider_session_id"] == "cs_0"))
      assert first["closed_reason"] == "void_refused"
    end

    test "leaves open what the provider did not confirm closed" do
      invoice = sent_invoice!()
      two_sessions(invoice, "cs_old", "cs_live")
      stripe(expire: %{"cs_old" => :completed, "cs_live" => :down})

      capture_log(fn ->
        assert {:error, :checkout_completed} = Billing.void_invoice(stored(invoice), "x")
      end)

      assert checkout(invoice)["closed_at"] == nil
    end

    test "and the provider's later word that it expired still answers for it" do
      invoice = sent_invoice!() |> with_session("cs_live")

      set_checkout(invoice, "cs_live", %{
        "closed_at" => ago(0),
        "closed_reason" => "void_refused"
      })

      {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "stripe", :checkout_unanswered)

      expired_event(invoice, "cs_live")

      assert flag(invoice) == nil
    end
  end

  describe "a dunning retry" do
    test "closes the session before it charges" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_open")
      subscription = past_due!(subscription)
      stripe(expire: :closed)

      assert {:ok, %Subscription{status: "active"}} = dun(subscription)

      assert paths() == [
               "POST /v1/checkout/sessions/cs_open/expire",
               "POST /v1/payment_intents"
             ]

      assert stored(invoice).status == "paid"
    end

    test "that cannot close the session counts no attempt and comes back tomorrow" do
      subscription = due!()
      subscription |> period_invoice!() |> with_session("cs_down")
      subscription = past_due!(subscription)
      stripe(expire: :down)

      capture_log(fn -> assert {:ok, :checkout_open} = dun(subscription) end)

      refute charged?(paths())
      assert stored(subscription).renewal_attempts == subscription.renewal_attempts
      assert [job] = dunning_queued()
      assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt
    end
  end

  describe "a first charge" do
    test "closes an open session before it charges" do
      subscription = first_charge_subscription!()
      invoice = subscription |> period_invoice!() |> with_session("cs_first_pay")
      stripe(expire: :closed)

      assert {:ok, %Subscription{status: "active"}} =
               SubscriptionCharge.first_charge(subscription)

      assert paths() == [
               "POST /v1/checkout/sessions/cs_first_pay/expire",
               "POST /v1/payment_intents"
             ]

      assert stored(invoice).status == "paid"
    end

    test "that cannot close it goes past due, to be retried, and does not end" do
      subscription = first_charge_subscription!()
      invoice = subscription |> period_invoice!() |> with_session("cs_first_pay")
      stripe(expire: :down)

      capture_log(fn ->
        assert {:error, {:first_charge_retrying, :checkout_open}} =
                 SubscriptionCharge.first_charge(subscription)
      end)

      refute charged?(paths())
      assert stored(subscription).status == "past_due"
      assert stored(invoice).status == "sent"
      assert [_] = dunning_queued()
    end

    test "of a session already paid through is left to an admin" do
      subscription = first_charge_subscription!()
      invoice = subscription |> period_invoice!() |> with_session("cs_first_pay")
      stripe(expire: :completed)

      capture_log(fn ->
        assert {:error, {:payment_uncertain, :payment_uncertain}} =
                 SubscriptionCharge.first_charge(subscription)
      end)

      refute charged?(paths())
      assert stored(subscription).status == "past_due"
      assert Invoice.payment_uncertain(stored(invoice))
    end
  end

  defp first_charge_subscription! do
    subscription = due!()

    subscription
    |> Ecto.Changeset.change(%{
      current_period_end: DateTime.truncate(DateTime.utc_now(), :second)
    })
    |> Repo.update!()
  end

  # -- money recorded after the fact ----------------------------------------------

  describe "mark_invoice_paid/2" do
    test "closes the session after the invoice is paid, outside the transaction" do
      invoice = sent_invoice!() |> with_session("cs_open")
      stripe(expire: :closed)

      assert {:ok, %Invoice{status: "paid"}} = Billing.mark_invoice_paid(invoice)

      assert [{"POST", "/v1/checkout/sessions/cs_open/expire", false}] = requests()
      assert checkout(invoice)["closed_at"]
    end

    test "stays paid when the session cannot be closed, and says so" do
      invoice = sent_invoice!() |> with_session("cs_down")
      stripe(expire: :down)

      log =
        capture_log(fn ->
          assert {:ok, %Invoice{status: "paid"}} = Billing.mark_invoice_paid(invoice)
        end)

      assert stored(invoice).status == "paid"
      assert checkout(invoice)["close_failed_at"]
      assert log =~ "could not be closed"
    end
  end

  describe "record_payment/3" do
    test "closes the session, and a new link is issued for the rest" do
      invoice = sent_invoice!() |> with_session("cs_whole")
      stripe(expire: :closed)

      assert {:ok, _} =
               Billing.record_payment(invoice, %{amount: "40.00", payment_method: "bank"}, nil)

      assert paths() == ["POST /v1/checkout/sessions/cs_whole/expire"]
      assert checkout(invoice)["closed_at"]

      assert {:ok, "https://checkout.stripe.test/cs_new"} =
               Billing.create_checkout_session(stored(invoice), :stripe,
                 success_url: "https://x.test/ok"
               )

      assert checkout(invoice)["provider_session_id"] == "cs_new"
    end

    test "no link for the rest, nor the old one, while the old session cannot be closed" do
      invoice = sent_invoice!() |> with_session("cs_stuck")
      stripe(expire: :down)

      capture_log(fn ->
        assert {:ok, _} =
                 Billing.record_payment(invoice, %{amount: "40.00", payment_method: "bank"}, nil)

        # The old link asks the full amount: it is not handed out again.
        assert {:error, :payment_service_unanswered} = click(invoice)
      end)

      refute "POST /v1/checkout/sessions" in paths()
      assert checkout(invoice)["provider_session_id"] == "cs_stuck"
    end

    test "keeps the record and names the failure when the close fails" do
      invoice = sent_invoice!() |> with_session("cs_down")
      stripe(expire: :down)

      log =
        capture_log(fn ->
          assert {:ok, _} =
                   Billing.record_payment(
                     invoice,
                     %{amount: "100.00", payment_method: "bank"},
                     nil
                   )
        end)

      assert stored(invoice).status == "paid"
      assert checkout(invoice)["close_failed_at"]
      assert log =~ "could not be closed"
    end

    test "the payment of the session itself closes it without asking the provider" do
      invoice = sent_invoice!() |> with_session("cs_self")
      stripe(expire: :completed)

      assert {:ok, %Invoice{status: "paid"}} =
               WebhookProcessor.process(checkout_completed(invoice, "cs_self"))

      assert paths() == []
      assert checkout(invoice)["closed_at"]
      refute checkout(invoice)["close_failed_at"]
    end

    test "a part payment of an invoice whose session was paid through waits for an admin" do
      invoice = sent_invoice!() |> with_session("cs_done")
      stripe(expire: :completed)

      capture_log(fn ->
        assert {:ok, _} =
                 Billing.record_payment(invoice, %{amount: "40.00", payment_method: "bank"}, nil)
      end)

      assert %{"reason" => ":checkout_completed"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "inside the caller's transaction nothing is asked of the provider" do
      invoice = sent_invoice!() |> with_session("cs_open")
      stripe(expire: :closed)

      Repo.transaction(fn ->
        {:ok, _} =
          Billing.record_payment(invoice, %{amount: "100.00", payment_method: "bank"}, nil)
      end)

      assert paths() == []
    end
  end

  # -- holds ------------------------------------------------------------------------

  describe "a held payment" do
    for reason <- ~w(currency_mismatch exceeds_remaining second_payment not_recorded) do
      test "#{reason} closes the open session" do
        invoice = sent_invoice!() |> with_session("cs_held")
        stripe(expire: :closed)

        assert {:ok, %Invoice{}} =
                 Billing.record_unbooked_payment(invoice, charge(), unquote(reason))

        assert [{"POST", "/v1/checkout/sessions/cs_held/expire", false}] = requests()
        assert checkout(invoice)["closed_at"]
      end
    end

    test "stays held when the session cannot be closed" do
      invoice = sent_invoice!() |> with_session("cs_down")
      stripe(expire: :down)

      log =
        capture_log(fn ->
          assert {:ok, %Invoice{}} =
                   Billing.record_unbooked_payment(invoice, charge(), "currency_mismatch")
        end)

      assert [_] = Invoice.unbooked_payments(stored(invoice))
      assert checkout(invoice)["close_failed_at"]
      assert log =~ "could not be closed"
    end

    test "that was already recorded asks nothing again" do
      invoice = sent_invoice!()
      held = charge()
      {:ok, _} = Billing.record_unbooked_payment(invoice, held, "currency_mismatch")
      invoice = invoice |> stored() |> with_session_unclosed()
      stripe(expire: :closed)

      assert {:ok, :already_recorded} =
               Billing.record_unbooked_payment(invoice, held, "currency_mismatch")

      assert paths() == []
    end

    test "an abandoned charge closes the session it left open" do
      subscription = due!("everypay")

      invoice =
        subscription |> period_invoice!() |> with_session("cs_abandoned", :stripe, 3600)

      made = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()

      {:ok, flagged} = Billing.put_payment_uncertain(stored(invoice), "everypay", :charge_started)

      flagged
      |> Ecto.Changeset.change(
        metadata: put_in(flagged.metadata, ["payment_uncertain", "at"], made)
      )
      |> Repo.update!()

      stripe(expire: :closed)

      capture_log(fn -> assert :interrupted = SubscriptionCharge.take_up_charge(invoice) end)

      assert [{"POST", "/v1/checkout/sessions/cs_abandoned/expire", false}] = requests()
      assert checkout(invoice)["closed_at"]
    end

    test "a charge that may have gone through offers no new session" do
      invoice = sent_invoice!()
      {:ok, _} = Billing.put_payment_uncertain(invoice, "everypay", :timeout)
      stripe(expire: :closed)

      assert {:error, :payment_under_review} =
               Billing.create_checkout_session(stored(invoice), :stripe,
                 success_url: "https://x.test/ok"
               )
    end

    test "placed while the session was being made, the session is closed and not handed out" do
      invoice = sent_invoice!()
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:request, conn.method, conn.request_path, Repo.in_transaction?()})

        if conn.request_path == "/v1/checkout/sessions" do
          {:ok, _} = Billing.record_unbooked_payment(invoice, charge(), "currency_mismatch")
        end

        answer(conn, :closed)
      end)

      assert {:error, :payment_under_review} =
               Billing.create_checkout_session(invoice, :stripe, success_url: "https://x.test/ok")

      assert "POST /v1/checkout/sessions/cs_new/expire" in paths()
      assert checkout(invoice) == nil
    end
  end

  # -- void -------------------------------------------------------------------------

  describe "void_invoice/3 on an invoice with money waiting for an admin" do
    test "is refused without touching the customer's session" do
      invoice = sent_invoice!() |> with_session("cs_open")
      stripe(expire: :closed)
      {:ok, _} = Billing.record_unbooked_payment(invoice, charge(), "currency_mismatch")
      held = invoice |> stored() |> with_session_unclosed()
      requests()

      assert {:error, :payment_under_review} = Billing.void_invoice(held)
      assert paths() == []
      assert stored(invoice).status == "sent"
    end

    test "is refused for a charge that may have gone through" do
      invoice = sent_invoice!()
      {:ok, _} = Billing.put_payment_uncertain(invoice, "everypay", :timeout)

      assert {:error, :payment_under_review} = Billing.void_invoice(stored(invoice))
      assert stored(invoice).status == "sent"
    end

    test "goes through with void_under_review: true" do
      invoice = sent_invoice!()
      {:ok, _} = Billing.put_payment_uncertain(invoice, "everypay", :timeout)

      assert {:ok, %Invoice{status: "void"}} =
               Billing.void_invoice(stored(invoice), "checked", void_under_review: true)
    end

    test "is not refused for a second payment on file" do
      invoice = sent_invoice!()
      {:ok, _} = Billing.record_unbooked_payment(invoice, charge(), "second_payment")

      assert {:ok, %Invoice{status: "void"}} = Billing.void_invoice(stored(invoice))
    end

    test "an ended subscription leaves such an invoice open and says so" do
      subscription = due!()
      invoice = period_invoice!(subscription)
      {:ok, _} = Billing.record_unbooked_payment(invoice, charge(), "currency_mismatch")

      log =
        capture_log(fn ->
          assert {:ok, %Subscription{status: "cancelled"}} =
                   SubscriptionCharge.end_subscription(subscription, "gone")
        end)

      assert stored(invoice).status == "sent"
      assert log =~ invoice.invoice_number
      assert log =~ "payment_under_review"
    end
  end

  # An open session on an invoice already held: what a session opened before the hold
  # looks like once the close failed.
  defp with_session_unclosed(invoice) do
    metadata =
      Map.put(invoice.metadata, "checkout", %{
        "provider_session_id" => "cs_left",
        "url" => "https://checkout.test/cs_left",
        "provider" => "stripe",
        "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "expires_at" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
      })

    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  defp charge do
    %{
      provider: "stripe",
      charge_id: "ch_#{System.unique_integer([:positive])}",
      amount: Decimal.new("100.00"),
      currency: "USD",
      event_id: nil
    }
  end

  defp checkout_completed(invoice, session_id) do
    %{
      event_id: "evt_#{System.unique_integer([:positive])}",
      provider: :stripe,
      type: "checkout.completed",
      data: %{
        mode: "payment",
        invoice_uuid: invoice.uuid,
        session_id: session_id,
        payment_status: "paid",
        amount_total:
          Invoice.remaining_amount(stored(invoice)) |> Decimal.mult(100) |> Decimal.to_integer(),
        currency: "eur",
        charge_id: "ch_#{System.unique_integer([:positive])}",
        payment_intent_id: nil
      }
    }
  end

  # -- what stays unknown -----------------------------------------------------------

  defp told?(admin, text) do
    {rows, _} = Notifications.list_for_user(admin.uuid)
    Enum.any?(rows, &(&1.metadata["notification_text"] =~ text))
  end

  defp switch_stripe_off, do: Settings.update_setting("billing_stripe_enabled", "false")

  describe "a provider that is switched off, or whose request crashes" do
    test "a card at another provider waits too, then an admin is asked" do
      subscription = due!("everypay")
      invoice = subscription |> period_invoice!() |> with_session("cs_off")
      stripe(expire: :closed)
      switch_stripe_off()

      capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      assert paths() == []
      assert checkout(invoice)["close_failed_at"]
      assert Helpers.unclosed_checkout_provider(stored(invoice)) == "stripe"
      # Nothing was asked of the card: no charge is in doubt.
      assert Invoice.payment_uncertain(stored(invoice)) == nil

      set_checkout(invoice, "cs_off", %{"expires_at" => ago(4 * @day)})

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)
      assert %{"reason" => ":checkout_unanswered"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "money recorded meanwhile: admins hear the session is not closed", %{admin: admin} do
      invoice = sent_invoice!() |> with_session("cs_off")
      switch_stripe_off()

      capture_log(fn -> assert {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)

      assert checkout(invoice)["close_failed_at"]
      assert told?(admin, "could not be closed")
    end

    test "a request that raises puts the charge off, and admins hear after money", %{
      admin: admin
    } do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_boom")
      stripe(expire: :raises)

      log = capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      assert checkout(invoice)["close_failed_at"]
      refute log =~ "zebra"

      capture_log(fn -> assert {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)
      assert told?(admin, "could not be closed")
    end

    test "a provider name this release does not know does not break the renewal" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_old")
      set_checkout(invoice, "cs_old", %{"provider" => "gone_provider_xyz"})

      capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      set_checkout(invoice, "cs_old", %{"expires_at" => ago(4 * @day)})
      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)
    end
  end

  describe "a new link when the old session is unknown to the keys" do
    test "is given, and the old one stays on record" do
      invoice = sent_invoice!() |> with_session("cs_a")
      stripe(expire: :gone)

      capture_log(fn ->
        assert {:ok, "https://checkout.stripe.test/cs_new"} =
                 Billing.create_checkout_session(stored(invoice), :stripe, success_url: "/s")
      end)

      assert [%{"provider_session_id" => "cs_a"} = old] = checkout(invoice)["earlier"]
      refute old["closed_at"]
    end
  end

  describe "a new link when the old session's provider is switched off or gone" do
    test "is given at another provider, and the old one stays on record" do
      invoice = sent_invoice!() |> with_session("cs_off")
      switch_stripe_off()

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "payment_link" => "https://everypay.test/pay",
          "payment_reference" => "ep_link",
          "payment_state" => "initial"
        })
      end)

      capture_log(fn ->
        assert {:ok, "https://everypay.test/pay"} =
                 Billing.create_checkout_session(stored(invoice), :everypay, success_url: "/s")
      end)

      assert [%{"provider_session_id" => "cs_off"} = old] = checkout(invoice)["earlier"]
      refute old["closed_at"]
      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end

    test "is given when the provider's name is not known any more, days later too" do
      invoice = sent_invoice!() |> with_session("cs_gone", :stripe, -4 * @day)
      set_checkout(invoice, "cs_gone", %{"provider" => "gone_provider_xyz"})
      stripe(expire: :closed)

      capture_log(fn ->
        assert {:ok, "https://checkout.stripe.test/cs_new"} = click(invoice)
      end)

      assert [%{"provider_session_id" => "cs_gone"}] = checkout(invoice)["earlier"]
      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end
  end

  describe "money recorded while the session was already paid through" do
    test "tells the admins when nothing is left due", %{admin: admin} do
      invoice = sent_invoice!() |> with_session("cs_paid")
      stripe(expire: :completed)

      capture_log(fn -> assert {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)

      assert told?(admin, "its payment page was also paid through")
      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end
  end

  describe "a webhook that lands between the provider's answer and the flag" do
    test "with the payment failed leaves no flag, and the charge follows" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_late")

      Req.Test.stub(__MODULE__, fn
        %{method: "GET"} = conn ->
          :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_late", "payment_failed")
          Req.Test.json(conn, %{"status" => "complete"})

        conn ->
          answer(conn, :completed)
      end)

      capture_log(fn -> renew(subscription) end)

      assert Invoice.payment_uncertain(stored(invoice)) == nil
      assert checkout(invoice)["closed_reason"] == "payment_failed"

      stripe(expire: :closed)
      assert {:ok, %Subscription{status: "active"}} = renew(subscription)
      assert charged?(paths())
    end
  end

  describe "a webhook that lands during a dunning retry" do
    test "with the payment failed leaves the next retry queued" do
      subscription = due!()
      invoice = subscription |> period_invoice!() |> with_session("cs_late")
      subscription = past_due!(subscription)

      Req.Test.stub(__MODULE__, fn
        %{method: "GET"} = conn ->
          :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_late", "payment_failed")
          Req.Test.json(conn, %{"status" => "complete"})

        conn ->
          answer(conn, :completed)
      end)

      capture_log(fn -> assert {:ok, :skipped} = dun(subscription) end)

      assert_enqueued(
        worker: SubscriptionDunningWorker,
        args: %{subscription_uuid: subscription.uuid}
      )
    end
  end

  # A provider that cannot close its sessions has nothing to be asked, on or off.
  test "a switched-off provider that cannot close sessions holds no charge back" do
    subscription = due!()
    invoice = subscription |> period_invoice!() |> with_session("ep_left", :everypay)
    Settings.update_setting("billing_everypay_enabled", "false")
    stripe(expire: :down)

    assert {:ok, %Subscription{status: "active"}} = renew(subscription)
    assert stored(invoice).status == "paid"
  end

  describe "a failed payment frees only what waits for it" do
    test "a session dunning left on record, when it reports its payment failed" do
      {subscription, invoice} = at_the_end(:cap)
      stripe(expire: :down)
      capture_log(fn -> dun(subscription) end)
      assert Invoice.payment_uncertain(stored(invoice))

      capture_log(fn ->
        :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_end", "payment_failed")
      end)

      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end

    test "not a doubt about another charge" do
      invoice = sent_invoice!() |> with_session("cs_one")

      {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "everypay", :charge_interrupted)

      set_checkout(invoice, "cs_one", %{
        "closed_at" => ago(10),
        "closed_reason" => "completed"
      })

      :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_one", "payment_failed")

      assert %{"reason" => ":charge_interrupted"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "money recorded in part does not drop a doubt about another charge" do
      invoice = sent_invoice!() |> with_session("cs_one")
      stripe(expire: :completed)
      {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "everypay", :charge_interrupted)

      capture_log(fn ->
        {:ok, _} =
          Billing.record_payment(
            stored(invoice),
            %{amount: Decimal.new("40.00"), payment_method: "bank"},
            fixture_user()
          )
      end)

      assert %{"reason" => ":charge_interrupted"} = Invoice.payment_uncertain(stored(invoice))
    end

    test "money recorded in full another way drops the wait for the session" do
      {_subscription, invoice} = left_unanswered()

      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)

      assert stored(invoice).status == "paid"
      assert flag(invoice) == nil
    end

    test "money recorded in full does not drop a doubt about another charge" do
      invoice = sent_invoice!() |> with_session("cs_one")
      stripe(expire: :closed)
      {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "everypay", :charge_interrupted)

      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)

      assert stored(invoice).status == "paid"
      assert %{"reason" => ":charge_interrupted"} = flag(invoice)
    end

    test "not the failure of a session the invoice does not hold" do
      {subscription, invoice} = at_the_end(:cap)
      stripe(expire: :down)
      capture_log(fn -> dun(subscription) end)
      assert flag(invoice)
      # Beside the open one, an earlier session whose payment failed long ago.
      current = stored(invoice)
      failed = %{"provider_session_id" => "cs_failed", "closed_at" => ago(10)}
      failed = Map.put(failed, "closed_reason", "payment_failed")

      current
      |> Ecto.Changeset.change(
        metadata: put_in(current.metadata, ["checkout", "earlier"], [failed])
      )
      |> Repo.update!()

      :ok = Billing.mark_checkout_session_closed(invoice.uuid, "cs_other", "payment_failed")

      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
    end

    test "a record of a broken shape does not fail the payment" do
      invoice = sent_invoice!() |> with_session("cs_one")
      set_checkout(invoice, "cs_one", %{"earlier" => ["not a record"]})

      capture_log(fn -> assert {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)

      assert stored(invoice).status == "paid"
    end

    # The refund is committed by then: whatever stops the closing (a lock the admin's
    # short wait gave up on, too) must not be answered as "nothing was written".
    test "nor the refund that voids the invoice" do
      invoice = sent_invoice!()

      {:ok, _} = Billing.record_payment(invoice, %{amount: "40.00", payment_method: "bank"}, nil)

      invoice = invoice |> stored() |> with_session("cs_one")
      set_checkout(invoice, "cs_one", %{"earlier" => ["not a record"]})

      capture_log(fn ->
        assert {:ok, _} =
                 Billing.record_refund(
                   stored(invoice),
                   %{amount: Decimal.new("40.00"), payment_method: "bank", description: "r"},
                   nil
                 )
      end)

      assert stored(invoice).status == "void"
    end
  end

  describe "a charge put off at a provider without idempotency keys" do
    test "leaves no mark that would read as a charge that may have gone through" do
      subscription = due!("everypay")
      invoice = subscription |> period_invoice!() |> with_session("cs_wait")
      stripe(expire: :down)

      capture_log(fn -> assert {:ok, :checkout_open} = renew(subscription) end)

      assert Invoice.payment_uncertain(stored(invoice)) == nil
    end
  end

  describe "closing after money was recorded" do
    test "does not hold the admin while the provider is slow", %{admin: admin} do
      Application.put_env(:phoenix_kit_billing, :checkout_close_timeout_ms, 100)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_billing, :checkout_close_timeout_ms)
      end)

      invoice = sent_invoice!() |> with_session("cs_slow")
      stripe(expire: {:slow, 30_000})

      {microseconds, _} =
        :timer.tc(fn ->
          capture_log(fn -> assert {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)
        end)

      assert microseconds < 10_000_000
      assert checkout(invoice)["close_failed_at"]
      assert told?(admin, "could not be closed")
    end

    test "reads a session back once, not with repeats" do
      invoice = sent_invoice!() |> with_session("cs_500")
      stripe(expire: :error500)
      paths()

      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(stored(invoice)) end)

      assert Enum.count(paths(), &(&1 == "GET /v1/checkout/sessions/cs_500")) == 1
    end
  end

  # -- the provider reports a session expired ---------------------------------------

  defp expired_event(invoice, session_id) do
    {:ok, event} =
      Providers.handle_webhook_event(:stripe, %{
        "id" => "evt_#{System.unique_integer([:positive])}",
        "type" => "checkout.session.expired",
        "data" => %{
          "object" => %{"id" => session_id, "metadata" => %{"invoice_uuid" => invoice.uuid}}
        }
      })

    capture_log(fn -> assert {:ok, :expired} = WebhookProcessor.process(event) end)
  end

  defp flag(invoice), do: Invoice.payment_uncertain(stored(invoice))

  # Four days past its expiry with no answer about it: flagged, the record closed.
  defp left_unanswered do
    {subscription, invoice} = billed_past_session(4 * @day)
    stripe(expire: :down)
    capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)
    requests()
    assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
    assert checkout(invoice)["closed_reason"] == "unanswered"
    {subscription, invoice}
  end

  describe "checkout.session.expired for a session an invoice waits for" do
    test "ends the wait on the provider's word, and the retry charges" do
      {subscription, invoice} = left_unanswered()

      expired_event(invoice, "cs_past")

      assert flag(invoice) == nil
      assert checkout(invoice)["closed_reason"] == "expired"

      assert %{"by" => "provider", "session_id" => "cs_past", "reason" => "checkout_expired"} =
               stored(invoice).metadata["payment_uncertain_lifted"]

      row = assert_activity_logged("billing.checkout_flag_lifted", resource_uuid: invoice.uuid)
      assert row.actor_uuid == nil
      refute_activity_logged("billing.payment_uncertain_cleared")

      assert [_] = dunning_queued()
      assert {:ok, %Subscription{status: "active"}} = dun(subscription)
      assert paths() == ["POST /v1/payment_intents"]
    end

    test "keeps who lifted it through a later change of the invoice" do
      {_subscription, invoice} = left_unanswered()
      expired_event(invoice, "cs_past")

      changeset = Invoice.changeset(stored(invoice), %{metadata: %{"note" => "x"}})

      assert %{"by" => "provider"} =
               Ecto.Changeset.get_field(changeset, :metadata)["payment_uncertain_lifted"]
    end

    test "after the attempts cap, lets dunning end the subscription" do
      {subscription, invoice} = at_the_end(:cap)
      stripe(expire: :down)
      capture_log(fn -> assert {:ok, :payment_uncertain} = dun(subscription) end)
      # Dunning's end does not wait: the session is still on record as open.
      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
      assert checkout(invoice)["closed_at"] == nil
      requests()

      expired_event(invoice, "cs_end")

      assert flag(invoice) == nil
      capture_log(fn -> dun(subscription) end)
      assert stored(subscription).status == "cancelled"
      assert stored(invoice).status == "void"
      refute charged?(paths())
    end

    test "of an ended subscription voids its invoice" do
      {subscription, invoice} = left_unanswered()

      capture_log(fn ->
        {:ok, _} = Billing.cancel_subscription(stored(subscription), immediately: true)
      end)

      expired_event(invoice, "cs_past")

      assert flag(invoice) == nil
      assert stored(invoice).status == "void"
      row = assert_activity_logged("billing.invoice_voided", resource_uuid: invoice.uuid)
      assert row.actor_uuid == nil
    end

    test "of an ended subscription whose invoice is void already just ends the wait" do
      {subscription, invoice} = left_unanswered()

      stored(invoice) |> Ecto.Changeset.change(status: "void") |> Repo.update!()

      capture_log(fn ->
        {:ok, _} = Billing.cancel_subscription(stored(subscription), immediately: true)
      end)

      log = expired_event(invoice, "cs_past")

      assert flag(invoice) == nil
      refute log =~ "left open"
      refute_activity_logged("billing.invoice_voided", resource_uuid: invoice.uuid)
    end

    test "leaves the wait while another session is unaccounted for" do
      {subscription, invoice} = billed_past_session(4 * @day)
      two_sessions(invoice, "cs_past", "cs_new")
      set_checkout(invoice, "cs_past", %{"expires_at" => ago(4 * @day)})
      set_checkout(invoice, "cs_new", %{"expires_at" => ago(4 * @day)})
      stripe(expire: :down)
      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      expired_event(invoice, "cs_past")
      assert flag(invoice)

      expired_event(invoice, "cs_new")
      assert flag(invoice) == nil
    end

    test "leaves the wait while another session is open at a provider that cannot close it" do
      {_subscription, invoice} = left_unanswered()
      current = stored(invoice)

      open = %{
        "provider" => "everypay",
        "provider_session_id" => "ep_open",
        "created_at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      current
      |> Ecto.Changeset.change(
        metadata: put_in(current.metadata, ["checkout", "earlier"], [open])
      )
      |> Repo.update!()

      expired_event(invoice, "cs_past")

      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
      assert checkout(invoice)["closed_reason"] == "expired"
      refute_activity_logged("billing.checkout_flag_lifted")
    end

    test "does not lift a doubt of another kind" do
      invoice = sent_invoice!() |> with_session("cs_past", :stripe, -@day)
      {:ok, _} = Billing.put_payment_uncertain(invoice, "stripe", :charge_interrupted)

      expired_event(invoice, "cs_past")

      assert %{"reason" => ":charge_interrupted"} = flag(invoice)
      assert checkout(invoice)["closed_reason"] == "expired"
    end

    test "delivered again, or for a session replaced long ago, lifts no later wait" do
      {_subscription, invoice} = left_unanswered()
      expired_event(invoice, "cs_past")

      # Another wait, on another session, and the old one's records as they can be:
      # settled, or replaced without having been closed at the provider.
      current = stored(invoice)
      at = DateTime.to_iso8601(DateTime.utc_now())

      metadata =
        Map.put(current.metadata, "checkout", %{
          "provider" => "stripe",
          "provider_session_id" => "cs_new",
          "closed_at" => at,
          "closed_reason" => "unanswered",
          "earlier" => [
            current.metadata["checkout"],
            %{
              "provider" => "stripe",
              "provider_session_id" => "cs_replaced",
              "closed_at" => at,
              "closed_reason" => "replaced"
            }
          ]
        })

      current = current |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
      {:ok, _} = Billing.put_payment_uncertain(current, "stripe", :checkout_unanswered)

      for old <- ["cs_past", "cs_replaced", "cs_never_recorded"] do
        expired_event(invoice, old)
        assert %{"reason" => ":checkout_unanswered"} = flag(invoice), old
      end
    end

    test "for a session settled long ago lifts nothing, even with no other awaited" do
      invoice = sent_invoice!() |> with_session("cs_replaced")

      set_checkout(invoice, "cs_replaced", %{"closed_at" => ago(0), "closed_reason" => "replaced"})

      {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "stripe", :checkout_unanswered)

      expired_event(invoice, "cs_replaced")

      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
      refute_activity_logged("billing.checkout_flag_lifted")
    end

    test "for an old session never closed leaves the wait for the newer one" do
      invoice = sent_invoice!()
      two_sessions(invoice, "cs_old", "cs_new")
      set_checkout(invoice, "cs_new", %{"closed_at" => ago(0), "closed_reason" => "unanswered"})
      {:ok, _} = Billing.put_payment_uncertain(stored(invoice), "stripe", :checkout_unanswered)

      expired_event(invoice, "cs_old")

      assert %{"reason" => ":checkout_unanswered"} = flag(invoice)
    end
  end
end
