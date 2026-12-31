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
  defp first_sent(subscription, hours) do
    invoice = invoice(subscription)
    at = DateTime.utc_now() |> DateTime.add(-hours, :hour) |> DateTime.to_iso8601()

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

    for status <- [401, 403, 429] do
      test "a #{status} is not the first request's answer: the request is kept" do
        {subscription, first} = unanswered!()
        stripe(failed(unquote(status), %{"type" => "invalid_request_error", "message" => "no"}))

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

    test "comes before a cancellation at the end of the period" do
      {subscription, _first} = unanswered!()

      stored(subscription)
      |> Ecto.Changeset.change(
        cancel_at_period_end: true,
        current_period_end: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
      )
      |> Repo.update!()

      # The period moved, so the invoice has to be of the new end.
      invoice = invoice(subscription)

      invoice
      |> Ecto.Changeset.change(
        metadata:
          Map.put(
            invoice.metadata,
            "period_end",
            DateTime.to_iso8601(stored(subscription).current_period_end)
          )
      )
      |> Repo.update!()

      Repo.delete_all(Oban.Job)
      capture_log(fn -> renew(subscription) end)

      assert stored(subscription).status == "past_due"
      assert [_job] = queued(subscription)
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

  # -- signup -------------------------------------------------------------------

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
