defmodule PhoenixKitBilling.SubscriptionStripeUnknownTest do
  @moduledoc """
  A Stripe charge whose answer does not say whether the money moved: a lost connection,
  a server error, a key still in use. Stripe answers the same request under the same
  key with the same payment, for 24 hours. So the request is written on the invoice
  before it is sent, and repeated as it was, every hour, for 23 hours from the first
  time. After that an admin is asked to look.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Errors, Invoice, PaymentMethod, Subscription, Transaction}
  alias PhoenixKitBilling.Providers.Types.WebhookEventData
  alias PhoenixKitBilling.WebhookProcessor

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  @unsure "may have gone through"

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Notifications.enable_system()
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_tax_enabled", "false")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    # The first user is the Owner: the admin alerts have an audience.
    %{admin: fixture_user()}
  end

  # -- the provider -------------------------------------------------------------

  # Every request is sent to the test: its path, idempotency key and body.
  defp stripe(answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      send(test_pid, {:asked, %{path: conn.request_path, key: key, body: body}})
      answer.(conn)
    end)
  end

  defp asked(acc \\ []) do
    receive do
      {:asked, request} -> asked(acc ++ [request])
    after
      0 -> acc
    end
  end

  defp succeeded do
    fn conn ->
      Req.Test.json(conn, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
    end
  end

  defp failed(status, error) do
    fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => error})
    end
  end

  defp server_error, do: failed(500, %{"type" => "api_error", "message" => "boom"})

  defp declined,
    do: failed(402, %{"type" => "card_error", "code" => "card_declined", "message" => "no"})

  defp lost, do: fn conn -> Req.Test.transport_error(conn, :timeout) end

  # -- subscriptions ------------------------------------------------------------

  defp card!(user, id \\ nil) do
    {:ok, method} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: "stripe",
        provider_payment_method_id: id || "pm_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

    method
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

  # Active, with its period about to end and nothing billed for it yet.
  defp due! do
    user = fixture_user()

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: plan!().uuid,
        payment_method_uuid: card!(user).uuid,
        trial_days: 30
      })

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
    |> Repo.update!()
  end

  # A renewal Stripe gave no answer for.
  defp unanswered!(answer \\ nil) do
    subscription = due!()
    stripe(answer || server_error())
    capture_log(fn -> renew(subscription) end)
    [first] = asked()
    {subscription, first}
  end

  defp renew(subscription) do
    SubscriptionRenewalWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp daily_run, do: SubscriptionRenewalWorker.perform(%Oban.Job{args: %{}})

  # The queued retry runs: its job is done with, so that the next one shows.
  defp dun(subscription) do
    stored = stored(subscription)
    Repo.update_all(Oban.Job, set: [state: "completed"])

    perform_job(SubscriptionDunningWorker, %{
      subscription_uuid: stored.uuid,
      period_end: DateTime.to_iso8601(stored.current_period_end)
    })
  end

  defp queued(subscription) do
    [worker: SubscriptionDunningWorker]
    |> all_enqueued()
    |> Enum.filter(&(&1.args["subscription_uuid"] == subscription.uuid))
  end

  defp queued_in_an_hour?(subscription) do
    case queued(subscription) do
      [job] -> abs(DateTime.diff(job.scheduled_at, DateTime.utc_now()) - 3600) < 60
      _ -> false
    end
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp invoice(subscription),
    do: Repo.one!(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid))

  defp mark(subscription), do: subscription |> invoice() |> Invoice.payment_uncertain()

  defp payments(subscription) do
    invoice = invoice(subscription)
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid))
  end

  # The first send was this long ago.
  defp first_sent(subscription, hours), do: first_sent_ago(subscription, hours * 3600)

  defp first_sent_ago(subscription, seconds) do
    invoice = invoice(subscription)
    at = DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()

    metadata =
      put_in(invoice.metadata, ["payment_uncertain", "request", "first_sent_at"], at)

    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  # The charge was started this long ago.
  defp started(subscription, seconds) do
    invoice = invoice(subscription)
    at = DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()
    metadata = put_in(invoice.metadata, ["payment_uncertain", "at"], at)
    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  defp alerts(user) do
    {rows, _total} = Notifications.list_for_user(user.uuid)
    Enum.count(rows, &(&1.metadata["notification_text"] =~ @unsure))
  end

  defp all_alerts(user) do
    {rows, _total} = Notifications.list_for_user(user.uuid)
    length(rows)
  end

  # -- the first answer ---------------------------------------------------------

  describe "a charge Stripe gave no clear answer for" do
    test "keeps the request on the invoice, counts no attempt and asks again in an hour", %{
      admin: admin
    } do
      {subscription, first} = unanswered!()

      assert %Subscription{status: "past_due", renewal_attempts: 0} = stored(subscription)
      invoice = invoice(subscription)

      assert %{"reason" => ":charge_unanswered", "provider" => "stripe", "request" => request} =
               mark(subscription)

      assert request["key"] == first.key
      assert request["amount"] == "5.00"
      assert request["currency"] == "EUR"
      assert request["payment_method_uuid"] == stored(subscription).payment_method_uuid
      assert request["description"] == "Subscription renewal"
      assert {:ok, _at, _} = DateTime.from_iso8601(request["first_sent_at"])
      assert Invoice.payment_under_review?(invoice)
      assert payments(subscription) == []
      assert queued_in_an_hour?(subscription)
      assert all_alerts(admin) == 0
    end

    for {name, status, error} <- [
          {"a key still in use", 409,
           %{"type" => "idempotency_error", "code" => "idempotency_key_in_use"}},
          {"a key in use, told by the status alone", 409, %{"type" => "idempotency_error"}},
          {"a key in use, whatever the type", 409,
           %{"type" => "api_error", "message" => "in use"}},
          {"a gateway error", 502, %{"type" => "api_error", "message" => "bad gateway"}}
        ] do
      test "is #{name}" do
        {subscription, _first} =
          unanswered!(failed(unquote(status), unquote(Macro.escape(error))))

        assert %{"reason" => ":charge_unanswered"} = mark(subscription)
        assert stored(subscription).renewal_attempts == 0
      end
    end

    test "is a lost connection" do
      {subscription, _first} = unanswered!(lost())
      assert %{"reason" => ":charge_unanswered"} = mark(subscription)
    end

    test "is a payment still processing" do
      {subscription, _first} =
        unanswered!(fn conn ->
          Req.Test.json(conn, %{"id" => "pi_1", "status" => "processing"})
        end)

      assert %{"reason" => ":charge_unanswered"} = mark(subscription)
    end
  end

  describe "an answer that says no money moved" do
    test "a declined card leaves no mark and is counted by dunning" do
      subscription = due!()
      stripe(declined())
      capture_log(fn -> renew(subscription) end)

      assert mark(subscription) == nil
      assert stored(subscription).status == "past_due"
    end

    for status <- [400, 401, 403, 404, 429] do
      test "a #{status} leaves no mark and dunning goes on as before" do
        subscription = due!()

        stripe(failed(unquote(status), %{"type" => "invalid_request_error", "message" => "no"}))

        capture_log(fn -> renew(subscription) end)

        assert mark(subscription) == nil
        assert [job] = queued(subscription)
        assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) > 80_000
      end
    end
  end

  # -- asking again -------------------------------------------------------------

  describe "asking again" do
    test "repeats the request word for word, and books one payment" do
      {subscription, first} = unanswered!()

      # The invoice was edited meanwhile, and the retry is another path with another
      # description of its own.
      invoice(subscription) |> Ecto.Changeset.change(notes: "edited") |> Repo.update!()
      stripe(succeeded())

      capture_log(fn -> dun(subscription) end)

      assert [again] = asked()
      assert again.key == first.key
      assert again.body == first.body
      assert invoice(subscription).status == "paid"
      assert [_one] = payments(subscription)
      assert mark(subscription) == nil
      assert %Subscription{status: "active", renewal_attempts: 0} = stored(subscription)
    end

    test "is queued again each time there is still no answer" do
      {subscription, first} = unanswered!()

      capture_log(fn -> dun(subscription) end)
      assert [%{key: key}] = asked()
      assert key == first.key
      assert queued_in_an_hour?(subscription)

      capture_log(fn -> dun(subscription) end)
      assert [_] = asked()
      assert queued_in_an_hour?(subscription)
      assert stored(subscription).renewal_attempts == 0
    end

    test "keeps the time of the first send" do
      {subscription, _first} = unanswered!()
      first_sent(subscription, 5)
      at = mark(subscription)["request"]["first_sent_at"]

      capture_log(fn -> dun(subscription) end)

      assert mark(subscription)["request"]["first_sent_at"] == at
    end

    test "a decline is the answer: counted, and the next try is a new request" do
      {subscription, first} = unanswered!()
      stripe(declined())

      capture_log(fn -> dun(subscription) end)

      assert [_] = asked()
      assert mark(subscription) == nil
      assert stored(subscription).renewal_attempts == 1

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)
      assert [%{key: key}] = asked()
      assert key != first.key
    end

    for status <- [400, 401, 403, 404, 429] do
      test "a #{status} is not the first request's answer: the request is kept" do
        {subscription, first} = unanswered!()
        error = %{"type" => "invalid_request_error", "code" => "resource_missing"}
        stripe(failed(unquote(status), error))

        capture_log(fn -> dun(subscription) end)

        assert [_] = asked()
        assert %{"reason" => ":charge_unanswered", "request" => request} = mark(subscription)
        assert request["key"] == first.key
        assert stored(subscription).renewal_attempts == 0
        assert queued_in_an_hour?(subscription)
      end
    end

    test "with Stripe switched off nothing is counted and the request is kept" do
      {subscription, first} = unanswered!()
      Settings.update_setting("billing_stripe_enabled", "false")

      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert mark(subscription)["request"]["key"] == first.key
      assert stored(subscription).renewal_attempts == 0
      assert queued_in_an_hour?(subscription)
    end

    test "comes before the attempts cap and the grace period" do
      {subscription, _first} = unanswered!()

      stored(subscription)
      |> Ecto.Changeset.change(
        renewal_attempts: 3,
        grace_period_end: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
      )
      |> Repo.update!()

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert [_] = asked()
      assert stored(subscription).status == "active"
    end

    test "after the payment arrived by webhook asks nothing" do
      {subscription, first} = unanswered!()
      invoice = invoice(subscription)

      event = %WebhookEventData{
        provider: :stripe,
        event_id: "evt_1",
        type: "payment.succeeded",
        data: %{
          invoice_uuid: invoice.uuid,
          amount_total: 500,
          currency: "eur",
          charge_id: "ch_1",
          payment_intent_id: "pi_1"
        }
      }

      capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end)
      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert invoice(subscription).status == "paid"
      assert [_one] = payments(subscription)
      assert mark(subscription) == nil
      assert stored(subscription).status == "active"
      assert first.key
    end

    test "waits for an open checkout session with the request kept" do
      {subscription, first} = unanswered!()
      invoice = invoice(subscription)
      expires = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

      checkout = %{
        "provider" => "stripe",
        "provider_session_id" => "cs_open",
        "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "expires_at" => expires
      }

      invoice
      |> Ecto.Changeset.change(metadata: Map.put(invoice.metadata, "checkout", checkout))
      |> Repo.update!()

      stripe(server_error())
      capture_log(fn -> dun(subscription) end)

      refute Enum.any?(asked(), &(&1.path == "/v1/payment_intents"))
      assert mark(subscription)["request"]["key"] == first.key
      assert queued_in_an_hour?(subscription)
    end
  end

  # -- the end of the window ----------------------------------------------------

  describe "after 23 hours" do
    test "an admin is asked once, and nothing more is sent", %{admin: admin} do
      {subscription, _first} = unanswered!()
      first_sent(subscription, 24)
      stripe(succeeded())

      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert queued(subscription) == []
      assert alerts(admin) == 1
      assert stored(subscription).renewal_attempts == 0

      capture_log(fn -> dun(subscription) end)
      assert asked() == []
      assert alerts(admin) == 1
    end

    test "the admin cannot clear the mark before" do
      {subscription, _first} = unanswered!()

      assert SubscriptionCharge.charge_in_progress?(mark(subscription))

      assert {:error, :subscription_busy} =
               Billing.confirm_no_payment_taken(invoice(subscription))

      assert mark(subscription)
    end

    test "once the admin found no payment, the retry is a new request" do
      {subscription, first} = unanswered!()
      first_sent(subscription, 24)
      capture_log(fn -> dun(subscription) end)

      assert {:ok, cleared} = Billing.confirm_no_payment_taken(invoice(subscription))
      assert Invoice.payment_uncertain(cleared) == nil

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert [%{key: key}] = asked()
      assert key != first.key
      assert invoice(subscription).status == "paid"
    end

    test "a card changed meanwhile goes to an admin instead" do
      {subscription, _first} = unanswered!()
      user = %{uuid: stored(subscription).user_uuid}

      stored(subscription)
      |> Ecto.Changeset.change(payment_method_uuid: card!(user).uuid)
      |> Repo.update!()

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
    end

    test "a card removed meanwhile goes to an admin instead" do
      {subscription, _first} = unanswered!()

      PaymentMethod
      |> Repo.get!(stored(subscription).payment_method_uuid)
      |> Ecto.Changeset.change(status: "removed")
      |> Repo.update!()

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
    end

    test "an invoice part paid meanwhile goes to an admin instead" do
      {subscription, _first} = unanswered!()

      {:ok, _transaction} =
        Billing.record_payment(
          invoice(subscription),
          %{amount: Decimal.new("2.00"), payment_method: "bank"},
          nil
        )

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
    end
  end

  # -- the daily run and a process that died -------------------------------------

  describe "the daily run" do
    test "queues a retry that was lost" do
      {subscription, _first} = unanswered!()
      Repo.delete_all(Oban.Job)

      capture_log(fn -> daily_run() end)

      assert [_job] = queued(subscription)
    end

    test "gives a cancelled subscription's request to an admin", %{admin: admin} do
      {subscription, _first} = unanswered!()

      stored(subscription)
      |> Ecto.Changeset.change(status: "cancelled")
      |> Repo.update!()

      capture_log(fn -> daily_run() end)

      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert alerts(admin) == 1
    end
  end

  describe "a process that died while Stripe was asked" do
    test "asks again with the same request once the charge is old" do
      subscription = due!()
      stripe(fn _conn -> raise "the process died here" end)
      capture_log(fn -> assert_raise RuntimeError, fn -> renew(subscription) end end)
      [first] = asked()

      assert %{"reason" => ":charge_started", "request" => _} = mark(subscription)
      stripe(succeeded())
      assert {:snooze, _} = renew(subscription)
      assert asked() == []

      started(subscription, 3600)
      capture_log(fn -> renew(subscription) end)

      assert [again] = asked()
      assert again.key == first.key
      assert again.body == first.body
      assert invoice(subscription).status == "paid"
      assert mark(subscription) == nil
    end

    test "a mark without a request is never sent again" do
      subscription = due!()
      stripe(server_error())
      capture_log(fn -> renew(subscription) end)
      asked()

      invoice = invoice(subscription)

      old = %{
        "id" => Ecto.UUID.generate(),
        "provider" => "everypay",
        "reason" => ":charge_started",
        "at" => DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
      }

      invoice
      |> Ecto.Changeset.change(metadata: Map.put(invoice.metadata, "payment_uncertain", old))
      |> Repo.update!()

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted", "provider" => "everypay"} = mark(subscription)
    end
  end

  # -- a key Stripe holds for another request -----------------------------------

  # Something was sent under this key before, with other words in it (the release
  # before this one, say). No repeat brings that payment back, and once Stripe has
  # forgotten the key, a repeat is a new payment.
  defp key_reused,
    do: failed(400, %{"type" => "idempotency_error", "message" => "Keys for idempotent requests"})

  # With an admin, one alert, and nothing asked of Stripe again, whatever runs.
  defp assert_left_to_admin(subscription, admin) do
    assert %{"reason" => ":idempotency_key_reused", "request" => %{"key" => _}} =
             mark(subscription)

    assert stored(subscription).status == "past_due"
    assert Invoice.payment_under_review?(invoice(subscription))
    assert payments(subscription) == []
    assert alerts(admin) == 1
    asked()

    stripe(succeeded())

    capture_log(fn ->
      for _ <- 1..24 do
        dun(subscription)
        daily_run()
      end
    end)

    assert asked() == []
    assert alerts(admin) == 1
  end

  # What is asked after the admin found no payment goes under a key of its own.
  defp assert_new_key_after_no_payment(subscription) do
    key = mark(subscription)["request"]["key"]
    assert {:ok, _} = Billing.confirm_no_payment_taken(invoice(subscription))

    stripe(succeeded())
    capture_log(fn -> dun(subscription) end)

    assert [again] = asked()
    assert again.key != key
  end

  describe "a key Stripe already holds for another request" do
    test "on a renewal goes to an admin at once, with no repeat", %{admin: admin} do
      subscription = due!()
      stripe(key_reused())
      capture_log(fn -> renew(subscription) end)

      assert [_once] = asked()
      assert queued(subscription) == []
      assert_left_to_admin(subscription, admin)
      assert_new_key_after_no_payment(subscription)
    end

    test "on a repeat goes to an admin, with no further repeat", %{admin: admin} do
      {subscription, _first} = unanswered!()
      stripe(key_reused())
      capture_log(fn -> dun(subscription) end)

      assert [_once] = asked()
      assert_left_to_admin(subscription, admin)
      assert_new_key_after_no_payment(subscription)
    end

    test "leaves no mark on the invoice once the payment arrives after all" do
      subscription = due!()
      stripe(key_reused())
      capture_log(fn -> renew(subscription) end)
      asked()

      event = %WebhookEventData{
        provider: :stripe,
        event_id: "evt_late",
        type: "payment.succeeded",
        data: %{
          invoice_uuid: invoice(subscription).uuid,
          amount_total: 500,
          currency: "eur",
          charge_id: "ch_1",
          payment_intent_id: "pi_1"
        }
      }

      capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end)
      stripe(succeeded())
      capture_log(fn -> retry(subscription) end)

      assert asked() == []
      assert invoice(subscription).status == "paid"
      assert mark(subscription) == nil
      assert stored(subscription).status == "active"
    end

    test "on a dunning attempt goes to an admin", %{admin: admin} do
      subscription = due!()
      stripe(declined())
      capture_log(fn -> renew(subscription) end)
      asked()

      stripe(key_reused())
      capture_log(fn -> dun(subscription) end)

      assert [_once] = asked()
      assert_left_to_admin(subscription, admin)
    end

    test "at signup says the charge may have gone through", %{admin: admin} do
      user = fixture_user()
      method = card!(user)
      stripe(key_reused())

      {result, _log} =
        with_log(fn ->
          Billing.create_subscription(user.uuid, %{
            subscription_type_uuid: plan!().uuid,
            payment_method_uuid: method.uuid
          })
        end)

      assert {:error, {:payment_uncertain, _} = reason} = result
      assert Errors.message(reason) =~ @unsure

      subscription = Repo.get_by!(Subscription, user_uuid: user.uuid)
      assert queued(subscription) == []
      assert_left_to_admin(subscription, admin)
    end
  end

  # -- set to cancel at the period end ------------------------------------------

  defp cancel!(subscription) do
    {:ok, cancelled} = Billing.cancel_subscription(stored(subscription))
    cancelled
  end

  # The period ended a minute ago, and its invoice with it.
  defp period_over!(subscription) do
    ends = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

    stored(subscription)
    |> Ecto.Changeset.change(
      current_period_start: DateTime.add(ends, -30, :day),
      current_period_end: ends
    )
    |> Repo.update!()

    invoice = invoice(subscription)
    metadata = Map.put(invoice.metadata, "period_end", DateTime.to_iso8601(ends))
    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  # The retry, with nothing left in the queue to shadow the one it schedules.
  defp retry(subscription) do
    stored = stored(subscription)
    Repo.delete_all(Oban.Job)

    perform_job(SubscriptionDunningWorker, %{
      subscription_uuid: stored.uuid,
      period_end: DateTime.to_iso8601(stored.current_period_end)
    })
  end

  defp queued_tomorrow?(subscription) do
    case queued(subscription) do
      [job] -> DateTime.diff(job.scheduled_at, DateTime.utc_now()) > 80_000
      _ -> false
    end
  end

  # A renewal Stripe refused.
  defp declined! do
    subscription = due!()
    stripe(declined())
    capture_log(fn -> renew(subscription) end)
    asked()
    subscription
  end

  defp open_checkout!(subscription) do
    invoice = invoice(subscription)

    checkout = %{
      "provider" => "stripe",
      "provider_session_id" => "cs_open",
      "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "expires_at" => DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    }

    invoice
    |> Ecto.Changeset.change(metadata: Map.put(invoice.metadata, "checkout", checkout))
    |> Repo.update!()
  end

  # `fun` runs while the open checkout is being closed, between the two transactions
  # of the charge.
  defp while_closing(fun) do
    stripe(fn conn ->
      if conn.request_path =~ "/checkout/sessions/" do
        unless Process.put(:closing_ran, true), do: fun.()
        Req.Test.json(conn, %{"id" => "cs_open", "status" => "expired"})
      else
        succeeded().(conn)
      end
    end)
  end

  defp charges(requests), do: Enum.filter(requests, &(&1.path == "/v1/payment_intents"))

  defp unanswered_first_period!(:signup) do
    user = fixture_user()
    method = card!(user)
    stripe(server_error())

    capture_log(fn ->
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: plan!().uuid,
        payment_method_uuid: method.uuid
      })
    end)

    asked()
    Repo.get_by!(Subscription, user_uuid: user.uuid)
  end

  defp unanswered_first_period!(:resume) do
    subscription = due!()
    ended = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)

    paused =
      subscription
      |> Ecto.Changeset.change(status: "paused", current_period_end: ended)
      |> Repo.update!()

    {:ok, resumed} = Billing.resume_subscription(paused)
    assert DateTime.compare(resumed.current_period_start, resumed.current_period_end) == :eq

    stripe(server_error())
    capture_log(fn -> renew(resumed) end)
    asked()
    resumed
  end

  describe "set to cancel at the period end, with no answer about the charge" do
    test "goes to an admin with the period still running, and is not repeated", %{admin: admin} do
      {subscription, _first} = unanswered!()
      cancel!(subscription)
      stripe(succeeded())

      capture_log(fn -> assert {:ok, :payment_uncertain} = retry(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert payments(subscription) == []
      assert alerts(admin) == 1
      assert queued(subscription) == []
      assert stored(subscription).renewal_attempts == 0
    end

    test "goes to an admin once the period is over, and the daily run ends it", %{admin: admin} do
      {subscription, _first} = unanswered!()
      cancel!(subscription)
      period_over!(subscription)
      stripe(succeeded())

      capture_log(fn -> renew(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert stored(subscription).status == "cancelled"
      assert alerts(admin) == 1
    end

    test "waits for a first charge running on an invoice made long ago" do
      {subscription, _first} = unanswered!()
      cancel!(subscription)
      period_over!(subscription)
      current = invoice(subscription)
      now = DateTime.utc_now()

      metadata =
        current.metadata
        |> put_in(["payment_uncertain", "reason"], ":charge_started")
        |> put_in(["payment_uncertain", "at"], DateTime.to_iso8601(now))
        |> put_in(
          ["payment_uncertain", "request", "first_sent_at"],
          now |> DateTime.add(-30, :hour) |> DateTime.to_iso8601()
        )

      current |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()

      assert {:snooze, _} = renew(subscription)
      assert stored(subscription).status == "past_due"
    end

    test "waits for a charge still running before it is ended" do
      {subscription, _first} = unanswered!()
      cancel!(subscription)
      period_over!(subscription)
      current = invoice(subscription)

      metadata =
        current.metadata
        |> put_in(["payment_uncertain", "reason"], ":charge_started")
        |> put_in(["payment_uncertain", "at"], DateTime.to_iso8601(DateTime.utc_now()))

      current |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
      stripe(succeeded())

      assert {:snooze, _} = renew(subscription)

      assert asked() == []
      assert %{"reason" => ":charge_started"} = mark(subscription)
      assert stored(subscription).status == "past_due"
    end

    for {name, started_by} <- [{"a signup", :signup}, {"a resume", :resume}] do
      test "after #{name} with no answer, cancelled an hour before the repeat", %{admin: admin} do
        subscription = unanswered_first_period!(unquote(started_by))
        cancel!(subscription)
        stripe(succeeded())

        capture_log(fn -> retry(subscription) end)

        assert asked() == []
        assert %{"reason" => ":charge_interrupted"} = mark(subscription)
        assert payments(subscription) == []
        assert alerts(admin) == 1

        capture_log(fn -> renew(subscription) end)
        assert asked() == []
        assert stored(subscription).status == "cancelled"
      end
    end
  end

  describe "a cancellation taken back while the daily run is ending it" do
    test "the request is queued again, not ended" do
      subscription = due!()
      stripe(server_error())
      capture_log(fn -> renew(subscription) end)
      asked()
      Repo.delete_all(Oban.Job)

      # What the job read a moment ago; the stored row no longer says so.
      read = %{stored(subscription) | cancel_at_period_end: true}

      assert {:ok, :charge_unanswered} = SubscriptionCharge.ask_again_before_ending(read)
      assert [_retry] = Repo.all(Oban.Job)
      assert stored(subscription).status == "past_due"
      assert asked() == []
    end
  end

  describe "set to cancel at the period end, after a decline" do
    test "dunning charges nothing and counts nothing, one job a day", %{admin: admin} do
      subscription = declined!()
      cancel!(subscription)
      stripe(succeeded())

      for _ <- 1..3 do
        capture_log(fn -> retry(subscription) end)
        assert queued_tomorrow?(subscription)
      end

      assert asked() == []
      assert mark(subscription) == nil
      assert %Subscription{status: "past_due", renewal_attempts: 1} = stored(subscription)
      assert alerts(admin) == 0
    end

    test "neither the attempts cap nor the grace period ends it: the date does" do
      subscription = declined!()
      cancel!(subscription)

      stored(subscription)
      |> Ecto.Changeset.change(
        renewal_attempts: 3,
        grace_period_end: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
      )
      |> Repo.update!()

      capture_log(fn -> retry(subscription) end)

      assert stored(subscription).status == "past_due"
      assert queued_tomorrow?(subscription)
    end

    test "the daily run ends it, and the waiting job then does nothing" do
      subscription = declined!()
      cancel!(subscription)
      capture_log(fn -> retry(subscription) end)
      [job] = queued(subscription)
      period_over!(subscription)
      stripe(succeeded())

      capture_log(fn -> daily_run() end)

      assert_enqueued(
        worker: SubscriptionRenewalWorker,
        args: %{subscription_uuid: subscription.uuid}
      )

      capture_log(fn -> renew(subscription) end)
      assert stored(subscription).status == "cancelled"
      assert invoice(subscription).status == "void"

      Repo.delete_all(Oban.Job)
      capture_log(fn -> assert :ok = perform_job(SubscriptionDunningWorker, job.args) end)

      assert asked() == []
      assert queued(subscription) == []
    end

    test "with the cancellation taken back, the waiting job charges" do
      subscription = declined!()
      cancel!(subscription)
      capture_log(fn -> retry(subscription) end)
      [job] = queued(subscription)

      # A past due subscription has no `resume_subscription/1`: a host writes the flag.
      stored(subscription) |> Ecto.Changeset.change(cancel_at_period_end: false) |> Repo.update!()
      stripe(succeeded())
      Repo.delete_all(Oban.Job)

      capture_log(fn -> perform_job(SubscriptionDunningWorker, job.args) end)

      assert [_] = asked()
      assert stored(subscription).status == "active"
    end

    test "after the admin found no payment, nothing is charged" do
      {subscription, _first} = unanswered!()
      first_sent(subscription, 24)
      capture_log(fn -> dun(subscription) end)
      cancel!(subscription)
      assert {:ok, _} = Billing.confirm_no_payment_taken(invoice(subscription))
      stripe(succeeded())

      capture_log(fn -> retry(subscription) end)

      assert asked() == []
      assert queued_tomorrow?(subscription)
    end

    test "a cancellation made while the checkout is closed stops the charge" do
      subscription = declined!()
      open_checkout!(subscription)
      while_closing(fn -> cancel!(subscription) end)

      capture_log(fn -> retry(subscription) end)

      assert charges(asked()) == []
      assert stored(subscription).status == "past_due"
      assert queued_tomorrow?(subscription)
    end

    test "a first payment that was declined is not collected either" do
      user = fixture_user()
      method = card!(user)
      stripe(server_error())

      capture_log(fn ->
        Billing.create_subscription(user.uuid, %{
          subscription_type_uuid: plan!().uuid,
          payment_method_uuid: method.uuid
        })
      end)

      subscription = Repo.get_by!(Subscription, user_uuid: user.uuid)
      stripe(declined())
      capture_log(fn -> retry(subscription) end)
      asked()

      cancel!(subscription)
      stripe(succeeded())
      capture_log(fn -> retry(subscription) end)

      assert asked() == []
      assert stored(subscription).status == "past_due"
    end

    test "a period already paid still moves on, with nothing asked" do
      subscription = declined!()
      cancel!(subscription)
      ends = stored(subscription).current_period_end

      capture_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice(subscription)) end)
      stripe(succeeded())
      capture_log(fn -> retry(subscription) end)

      assert asked() == []
      assert %Subscription{status: "active"} = paid = stored(subscription)
      assert DateTime.compare(paid.current_period_end, ends) == :gt
    end

    test "a trial is not charged: it ends" do
      user = fixture_user()

      {:ok, subscription} =
        Billing.create_subscription(user.uuid, %{
          subscription_type_uuid: plan!().uuid,
          payment_method_uuid: card!(user).uuid,
          trial_days: 3
        })

      cancel!(subscription)
      ends = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)

      stored(subscription)
      |> Ecto.Changeset.change(current_period_end: ends, trial_end: ends)
      |> Repo.update!()

      stripe(succeeded())
      capture_log(fn -> renew(subscription) end)

      assert asked() == []
      assert stored(subscription).status == "cancelled"
    end
  end

  # -- voiding while the request waits ------------------------------------------

  describe "voiding the invoice" do
    test "is refused while the request may still be repeated, checked or not" do
      {subscription, _first} = unanswered!()
      open_checkout!(subscription)
      stripe(succeeded())

      assert {:error, :payment_under_review} =
               Billing.void_invoice(invoice(subscription), "no longer owed")

      assert {:error, :subscription_busy} =
               Billing.void_invoice(invoice(subscription), "no longer owed",
                 void_under_review: true
               )

      assert invoice(subscription).status == "sent"
      assert asked() == []
    end

    test "with the check goes through once an admin has it" do
      {subscription, _first} = unanswered!()
      first_sent(subscription, 24)
      capture_log(fn -> dun(subscription) end)

      capture_log(fn ->
        assert {:ok, %Invoice{status: "void"}} =
                 Billing.void_invoice(invoice(subscription), "no longer owed",
                   void_under_review: true
                 )
      end)
    end
  end

  # -- what the repeat rests on ---------------------------------------------------

  describe "the time of the first send" do
    test "more than five minutes ahead of the clock cannot be trusted", %{admin: admin} do
      {subscription, _first} = unanswered!()
      first_sent_ago(subscription, -330)
      stripe(succeeded())

      refute SubscriptionCharge.charge_in_progress?(mark(subscription))
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert alerts(admin) == 1
    end

    test "a little ahead is a difference of clocks" do
      {subscription, _first} = unanswered!()
      first_sent_ago(subscription, -270)
      stripe(succeeded())

      capture_log(fn -> dun(subscription) end)

      assert [_] = asked()
      assert invoice(subscription).status == "paid"
    end

    test "a minute inside 23 hours the request is repeated" do
      {subscription, _first} = unanswered!()
      first_sent_ago(subscription, 23 * 3600 - 60)
      stripe(succeeded())

      capture_log(fn -> dun(subscription) end)

      assert [_] = asked()
    end

    test "a minute past 23 hours it is not" do
      {subscription, _first} = unanswered!()
      first_sent_ago(subscription, 23 * 3600 + 60)
      stripe(succeeded())

      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
    end
  end

  # The release before this one may have used the key of a first attempt at any time
  # since the invoice was made.
  describe "the key of a first attempt" do
    test "is dated from the invoice: no repeat past what Stripe may remember", %{admin: admin} do
      subscription = due!()
      stripe(fn _conn -> raise "the old release died here" end)
      capture_log(fn -> assert_raise RuntimeError, fn -> renew(subscription) end end)
      [_first] = asked()
      current = invoice(subscription)
      made = DateTime.utc_now() |> DateTime.add(-23, :hour) |> DateTime.truncate(:second)

      current
      |> Ecto.Changeset.change(
        inserted_at: made,
        metadata: Map.delete(current.metadata, "payment_uncertain")
      )
      |> Repo.update!()

      stripe(server_error())
      capture_log(fn -> renew(subscription) end)
      assert [_once] = asked()
      assert mark(subscription)["request"]["first_sent_at"] == DateTime.to_iso8601(made)

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert alerts(admin) == 1
    end

    test "a key taken after \"no payment\" is dated from its own send" do
      subscription = due!()
      stripe(server_error())
      capture_log(fn -> renew(subscription) end)
      cancel!(subscription)
      capture_log(fn -> retry(subscription) end)
      made = DateTime.utc_now() |> DateTime.add(-30, :hour) |> DateTime.truncate(:second)
      invoice(subscription) |> Ecto.Changeset.change(inserted_at: made) |> Repo.update!()
      {:ok, _} = Billing.confirm_no_payment_taken(invoice(subscription))

      stored(subscription)
      |> Ecto.Changeset.change(cancel_at_period_end: false)
      |> Repo.update!()

      asked()

      capture_log(fn -> retry(subscription) end)

      assert [%{key: key}] = asked()
      assert key == "#{invoice(subscription).uuid}-0-c1"
      assert SubscriptionCharge.charge_in_progress?(mark(subscription))
    end

    test "a later attempt is dated from its own first send" do
      subscription = declined!()
      made = DateTime.utc_now() |> DateTime.add(-30, :hour) |> DateTime.truncate(:second)
      invoice(subscription) |> Ecto.Changeset.change(inserted_at: made) |> Repo.update!()
      stripe(server_error())

      capture_log(fn -> retry(subscription) end)

      assert [_] = asked()
      assert SubscriptionCharge.charge_in_progress?(mark(subscription))
    end
  end

  describe "a request that no longer fits its invoice or subscription" do
    for {name, change} <- [
          {"another currency", :currency},
          {"an invoice that cannot be paid", :status},
          {"a period that has moved", :period},
          {"a plan that is gone", :plan}
        ] do
      test "for #{name} goes to an admin", %{admin: admin} do
        {subscription, _first} = unanswered!()
        misfit!(subscription, unquote(change))
        stripe(succeeded())

        capture_log(fn -> daily_run() end)

        assert asked() == []
        assert %{"reason" => ":charge_interrupted"} = mark(subscription)
        assert alerts(admin) == 1
      end
    end

    test "found so only under the lock is not sent, and stays on the invoice" do
      {subscription, first} = unanswered!()
      open_checkout!(subscription)

      while_closing(fn ->
        {:ok, _} =
          Billing.record_payment(
            invoice(subscription),
            %{amount: Decimal.new("2.00"), payment_method: "bank"},
            nil
          )
      end)

      capture_log(fn -> dun(subscription) end)

      assert charges(asked()) == []
      assert %{"reason" => ":charge_unanswered", "request" => request} = mark(subscription)
      assert request["key"] == first.key
    end

    test "with a payment held for an admin is not sent, and stays on the invoice" do
      {subscription, first} = unanswered!()

      {:ok, _} =
        Billing.record_unbooked_payment(
          invoice(subscription),
          %{
            provider: "stripe",
            charge_id: "ch_x",
            payment_intent_id: "pi_x",
            amount: Decimal.new("5.00"),
            currency: "USD",
            event_id: "evt_x"
          },
          "currency_mismatch"
        )

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert asked() == []
      assert %{"reason" => ":charge_unanswered", "request" => request} = mark(subscription)
      assert request["key"] == first.key
    end
  end

  defp misfit!(subscription, :currency),
    do: invoice(subscription) |> Ecto.Changeset.change(currency: "USD") |> Repo.update!()

  defp misfit!(subscription, :status),
    do: invoice(subscription) |> Ecto.Changeset.change(status: "draft") |> Repo.update!()

  defp misfit!(subscription, :period) do
    current = stored(subscription)
    ends = DateTime.add(current.current_period_end, 1, :day)
    current |> Ecto.Changeset.change(current_period_end: ends) |> Repo.update!()
  end

  defp misfit!(subscription, :plan),
    do:
      stored(subscription)
      |> Ecto.Changeset.change(subscription_type_uuid: nil)
      |> Repo.update!()

  describe "what settles a repeat" do
    for {name, answer} <- [
          {"a card that needs its holder",
           {200, %{"id" => "pi_1", "status" => "requires_action"}}},
          {"an expired card",
           {402, %{"error" => %{"type" => "card_error", "code" => "expired_card"}}}},
          {"another card error",
           {402, %{"error" => %{"type" => "card_error", "code" => "incorrect_cvc"}}}}
        ] do
      test "#{name} does" do
        {subscription, _first} = unanswered!()
        {status, body} = unquote(Macro.escape(answer))
        stripe(fn conn -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body) end)

        capture_log(fn -> dun(subscription) end)

        assert [_] = asked()
        assert mark(subscription) == nil
        assert stored(subscription).renewal_attempts == 1
      end
    end

    test "the key sent again is the stored one, whatever has changed since" do
      {subscription, first} = unanswered!()
      stored(subscription) |> Ecto.Changeset.change(renewal_attempts: 1) |> Repo.update!()
      stripe(succeeded())

      capture_log(fn -> dun(subscription) end)

      assert [again] = asked()
      assert again.key == first.key
    end

    test "each time an admin finds no payment the next request has a key of its own" do
      {subscription, first} = unanswered!()

      second =
        Enum.map_reduce(1..2, nil, fn _, _ ->
          first_sent(subscription, 24)
          capture_log(fn -> dun(subscription) end)
          {:ok, _} = Billing.confirm_no_payment_taken(invoice(subscription))
          stripe(server_error())
          capture_log(fn -> dun(subscription) end)
          [%{key: key}] = asked()
          {key, nil}
        end)
        |> elem(0)

      assert length(Enum.uniq([first.key | second])) == 3
    end
  end

  # -- signup -------------------------------------------------------------------

  # -- after the end ------------------------------------------------------------

  # A renewal with no answer, cancelled, and ended by the daily run: the invoice stays
  # open with the mark, for an admin.
  defp ended_with_mark! do
    {subscription, _first} = unanswered!()
    cancel!(subscription)
    period_over!(subscription)
    capture_log(fn -> renew(subscription) end)
    assert stored(subscription).status == "cancelled"
    assert %{"reason" => ":charge_interrupted"} = mark(subscription)
    subscription
  end

  defp paid_late!(subscription) do
    event = %WebhookEventData{
      provider: :stripe,
      event_id: "evt_late_#{System.unique_integer([:positive])}",
      type: "payment.succeeded",
      data: %{
        invoice_uuid: invoice(subscription).uuid,
        amount_total: 500,
        currency: "eur",
        charge_id: "ch_1",
        payment_intent_id: "pi_1"
      }
    }

    capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end)
  end

  defp told(user, text) do
    {rows, _total} = Notifications.list_for_user(user.uuid)
    Enum.count(rows, &(&1.metadata["notification_text"] =~ text))
  end

  describe "a payment that arrives after the subscription ended" do
    test "is recorded, and an admin is told to refund it", %{admin: admin} do
      subscription = ended_with_mark!()

      paid_late!(subscription)

      assert invoice(subscription).status == "paid"
      assert [_payment] = payments(subscription)
      assert told(admin, "after its subscription had ended") == 1
      assert stored(subscription).status == "cancelled"
    end

    test "of a subscription still running is told as any payment", %{admin: admin} do
      {subscription, _first} = unanswered!()

      paid_late!(subscription)

      assert invoice(subscription).status == "paid"
      assert told(admin, "after its subscription had ended") == 0
    end
  end

  describe "\"no payment was taken\" on an ended subscription's invoice" do
    test "voids it, as ending does, and no payment link is made" do
      subscription = ended_with_mark!()
      stripe(succeeded())
      # The repeat queued by the first charge is not what this is about.
      Repo.delete_all(Oban.Job)

      assert {:ok, voided} = Billing.confirm_no_payment_taken(invoice(subscription))

      assert voided.status == "void"
      assert invoice(subscription).status == "void"
      assert mark(subscription) == nil
      assert queued(subscription) == []

      assert {:error, :invoice_not_payable} =
               Billing.create_checkout_session(invoice(subscription), :stripe,
                 success_url: "https://example.test/ok"
               )

      assert asked() == []
    end

    test "of a subscription set to cancel but still running leaves it open" do
      {subscription, _first} = unanswered!()
      cancel!(subscription)
      capture_log(fn -> retry(subscription) end)

      assert {:ok, cleared} = Billing.confirm_no_payment_taken(invoice(subscription))

      assert cleared.status == "sent"
      assert mark(subscription) == nil
    end
  end

  describe "a first payment with no answer" do
    test "leaves the subscription past due and asks again in an hour" do
      user = fixture_user()
      method = card!(user)
      stripe(server_error())

      {result, _log} =
        with_log(fn ->
          Billing.create_subscription(user.uuid, %{
            subscription_type_uuid: plan!().uuid,
            payment_method_uuid: method.uuid
          })
        end)

      assert {:error, {:first_charge_retrying, :charge_unanswered} = reason} = result
      assert Errors.message(reason) =~ "not be taken twice"

      subscription = Repo.get_by!(Subscription, user_uuid: user.uuid)
      assert subscription.status == "past_due"
      assert subscription.renewal_attempts == 0
      assert queued_in_an_hour?(subscription)
      [first] = asked()

      stripe(succeeded())
      capture_log(fn -> dun(subscription) end)

      assert [again] = asked()
      assert again.key == first.key
      assert again.body == first.body
      assert stored(subscription).status == "active"
    end
  end
end
