defmodule PhoenixKitBilling.SubscriptionEventsTest do
  @moduledoc """
  What `PhoenixKitBilling.Events` says about a subscription: a period that moved on and
  a status that changed are announced once, whoever made the change, and only once it
  is committed.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Events, Invoice, PaymentMethod, Providers, Subscription}
  alias PhoenixKitBilling.Providers.Types.CheckoutSession
  alias PhoenixKitBilling.WebhookProcessor

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Settings.update_setting("billing_tax_enabled", "false")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    :ok = Events.subscribe_subscriptions()
  end

  # -- the provider -------------------------------------------------------------

  # `during` runs where the provider would be answering.
  defp approve(during \\ fn -> :ok end) do
    Req.Test.stub(__MODULE__, fn conn ->
      during.()
      id = System.unique_integer([:positive])

      Req.Test.json(conn, %{
        "id" => "pi_#{id}",
        "status" => "succeeded",
        "latest_charge" => "ch_#{id}"
      })
    end)
  end

  defp decline(during \\ fn -> :ok end) do
    answer(402, %{"code" => "card_declined", "message" => "Declined"}, during)
  end

  defp fail(during \\ fn -> :ok end),
    do: answer(500, %{"type" => "api_error", "message" => "Try again"}, during)

  defp answer(status, error, during) do
    Req.Test.stub(__MODULE__, fn conn ->
      during.()
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => error})
    end)
  end

  # Stripe's event of the charge made for the subscriber's only invoice.
  defp charge_webhook(user) do
    invoice = Repo.get_by!(Invoice, user_uuid: user.uuid)

    payload = %{
      "id" => "evt_#{System.unique_integer([:positive])}",
      "type" => "payment_intent.succeeded",
      "data" => %{
        "object" => %{
          "id" => "pi_webhook",
          "latest_charge" => "ch_webhook",
          "amount" => 500,
          "currency" => "eur",
          "metadata" => %{"invoice_uuid" => invoice.uuid}
        }
      }
    }

    {:ok, event} = Providers.handle_webhook_event(:stripe, payload)
    {:ok, _} = WebhookProcessor.process(event)
  end

  # -- the subscription ---------------------------------------------------------

  defp plan!(attrs \\ %{}) do
    {:ok, type} =
      %{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      }
      |> Map.merge(attrs)
      |> Billing.create_subscription_type()

    type
  end

  defp card!(user, provider \\ "stripe") do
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

  # Active and due within the hour, unless `fields` say otherwise. What making it
  # announced is thrown away.
  defp subscription!(fields \\ [], plan \\ %{}) do
    user = fixture_user()

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: plan!(plan).uuid,
        payment_method_uuid: card!(user, Keyword.get(fields, :provider, "stripe")).uuid,
        trial_days: 30
      })

    changes =
      [status: "active", trial_end: nil, current_period_end: in_seconds(3600)]
      |> Keyword.merge(Keyword.delete(fields, :provider))
      |> Map.new()

    changed = subscription |> Ecto.Changeset.change(changes) |> Repo.update!()
    _ = events()
    changed
  end

  defp past_due!(fields \\ []) do
    subscription!([status: "past_due", grace_period_end: in_seconds(3 * 86_400)] ++ fields)
  end

  defp in_seconds(seconds) do
    DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.truncate(:second)
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp renew(subscription) do
    perform(SubscriptionRenewalWorker, subscription)
  end

  defp dun(subscription), do: perform(SubscriptionDunningWorker, subscription)

  defp perform(worker, subscription) do
    {result, _log} =
      with_log(fn ->
        worker.perform(%Oban.Job{args: %{"subscription_uuid" => subscription.uuid}})
      end)

    result
  end

  # The charge's mark is older than a live charge could be.
  defp age_charge(subscription) do
    invoice = Repo.get_by!(Invoice, subscription_uuid: subscription.uuid)
    long_ago = DateTime.to_iso8601(in_seconds(-3600))

    invoice
    |> Ecto.Changeset.change(
      metadata: put_in(invoice.metadata, ["payment_uncertain", "at"], long_ago)
    )
    |> Repo.update!()
  end

  # The events since the last call, in the order they came: a status change as
  # `{old, new}`.
  defp events(acc \\ []) do
    receive do
      {:subscription_status_changed, %Subscription{}, old, new} -> events([{old, new} | acc])
      {event, %Subscription{}} -> events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "the daily renewal" do
    test "announces a paid period once, and a repeated job nothing" do
      subscription = subscription!()
      approve()

      assert {:ok, _} = renew(subscription)
      assert_received {:subscription_renewed, %Subscription{} = renewed}
      assert renewed.uuid == subscription.uuid
      assert renewed.current_period_end == stored(subscription).current_period_end
      assert DateTime.compare(renewed.current_period_end, subscription.current_period_end) == :gt
      assert events() == []

      # The same job again: what it was queued for is done.
      SubscriptionCharge.run(subscription,
        description: "Again",
        due?: &(&1.current_period_end == subscription.current_period_end),
        declined: fn _locked, reason -> {:error, reason} end
      )

      assert events() == []
    end

    test "announces it on the subscriber's own topic too" do
      subscription = subscription!()
      other = subscription!()

      Phoenix.PubSub.unsubscribe(
        :phoenix_kit_internal_pubsub,
        "phoenix_kit:billing:subscriptions"
      )

      Events.subscribe_user_subscriptions(subscription.user_uuid)
      approve()

      assert {:ok, _} = renew(subscription)
      assert {:ok, _} = renew(other)

      assert events() == [:subscription_renewed]
    end

    test "announces a declined one as past due, once" do
      subscription = subscription!()
      decline()

      assert {:ok, _} = renew(subscription)
      assert events() == [{"active", "past_due"}]

      assert {:ok, :skipped} = renew(subscription)
      assert events() == []
    end

    test "announces one with no card as past due" do
      subscription = subscription!(payment_method_uuid: nil)

      assert {:ok, _} = renew(subscription)
      assert events() == [{"active", "past_due"}]
    end

    test "announces a paid trial as renewed, and active" do
      subscription = subscription!(status: "trialing", current_period_end: in_seconds(-60))
      approve()

      assert {:ok, _} = renew(subscription)
      assert events() == [:subscription_renewed, {"trialing", "active"}]
    end

    test "announces the next period of a free plan" do
      subscription = subscription!([], %{price: Decimal.new(0)})

      assert {:ok, _} = renew(subscription)
      assert events() == [:subscription_renewed]
    end

    test "announces a period its charge's webhook paid, when it moves on" do
      subscription = subscription!()
      approve(fn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> renew(subscription) end

      charge_webhook(%{uuid: subscription.user_uuid})
      assert events() == []

      assert {:ok, _} = renew(subscription)
      assert events() == [:subscription_renewed]
    end

    test "announces only the past due of a charge the ledger refused" do
      subscription = subscription!()

      approve(fn ->
        Repo.update_all(from(i in Invoice, where: i.user_uuid == ^subscription.user_uuid),
          set: [status: "void"]
        )
      end)

      assert {:ok, _} = renew(subscription)
      assert events() == [{"active", "past_due"}]
    end

    test "announces one whose payment page was paid through as past due, once" do
      subscription = subscription!()
      paid_through_page!(subscription)

      assert {:ok, :payment_uncertain} = renew(subscription)
      assert events() == [{"active", "past_due"}]

      assert {:ok, _} = renew(subscription)
      assert events() == []
    end

    test "announces after the commit" do
      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler,
        [:phoenix_kit_billing, :test, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if query in ["begin", "commit"] and self() == test_pid,
            do: send(test_pid, {:sql, query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      subscription = subscription!()
      decline()
      flush_sql()
      assert {:ok, _} = renew(subscription)

      # Everything that was begun by then is committed.
      before_event = sql_until_event()
      assert "begin" in before_event

      assert Enum.count(before_event, &(&1 == "begin")) ==
               Enum.count(before_event, &(&1 == "commit"))
    end
  end

  # The period's invoice with a checkout session that the provider says is completed,
  # and no webhook yet.
  defp paid_through_page!(subscription) do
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

    :ok =
      Billing.record_checkout_session(invoice, :stripe, %CheckoutSession{
        id: "cs_done",
        url: "https://checkout.test/cs_done",
        provider: :stripe,
        expires_at: in_seconds(3600)
      })

    Req.Test.stub(__MODULE__, fn
      %{method: "GET"} = conn ->
        Req.Test.json(conn, %{"status" => "complete"})

      conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => %{"message" => "not in an expirable state"}})
    end)
  end

  defp flush_sql do
    receive do
      {:sql, _} -> flush_sql()
    after
      0 -> :ok
    end
  end

  # In the order they were sent, all by this process.
  defp sql_until_event(acc \\ []) do
    receive do
      {:sql, query} -> sql_until_event([query | acc])
      {:subscription_status_changed, _subscription, _old, _new} -> acc
    after
      0 -> flunk("no event")
    end
  end

  describe "dunning" do
    test "announces a paid retry as renewed, and active again" do
      subscription = past_due!()
      approve()

      assert {:ok, _} = dun(subscription)
      assert events() == [:subscription_renewed, {"past_due", "active"}]
    end

    test "announces nothing for a declined retry" do
      subscription = past_due!()
      decline()

      assert {:ok, _} = dun(subscription)
      assert events() == []
    end

    test "announces the end of a subscription as cancelled, once" do
      subscription = past_due!(grace_period_end: in_seconds(-60))

      assert {:ok, _} = dun(subscription)
      assert events() == [{"past_due", "cancelled"}, :subscription_cancelled]

      assert :ok = dun(subscription)
      assert events() == []
    end

    test "announces a period marked paid by hand when it moves on" do
      subscription = subscription!()
      decline()
      assert {:ok, _} = renew(subscription)
      _ = events()

      invoice = Repo.get_by!(Invoice, subscription_uuid: subscription.uuid)
      assert {:ok, _} = Billing.mark_invoice_paid(invoice)
      assert events() == []

      assert {:ok, _} = dun(subscription)
      assert events() == [:subscription_renewed, {"past_due", "active"}]
    end
  end

  describe "a period whose invoice a full refund voided" do
    defp refund!(subscription) do
      invoice = Repo.get_by!(Invoice, subscription_uuid: subscription.uuid)
      refund = %{amount: Decimal.new("5.00"), payment_method: "bank", description: "All"}
      with_log(fn -> {:ok, _} = Billing.record_refund(invoice, refund, nil) end)
      assert Repo.reload!(invoice).status == "void"
    end

    test "is announced as renewed by the run that moves it on, not by the refund" do
      subscription = subscription!()
      approve(fn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> renew(subscription) end
      charge_webhook(%{uuid: subscription.user_uuid})
      refund!(subscription)
      assert events() == []

      assert {:ok, _} = renew(subscription)
      assert events() == [:subscription_renewed]
    end

    test "is announced as renewed and active again when it was past due" do
      subscription = subscription!()
      decline()
      renew(subscription)
      invoice = Repo.get_by!(Invoice, subscription_uuid: subscription.uuid)
      with_log(fn -> {:ok, _} = Billing.mark_invoice_paid(invoice) end)
      refund!(subscription)
      assert events() == [{"active", "past_due"}]

      dun(subscription)
      assert events() == [:subscription_renewed, {"past_due", "active"}]
    end
  end

  defp everypay(_context) do
    for {field, value} <- [
          enabled: "true",
          api_username: "t",
          api_secret: "s",
          account_name: "E"
        ] do
      Settings.update_setting("billing_everypay_#{field}", value)
    end

    options = [plug: {Req.Test, __MODULE__}]
    Application.put_env(:phoenix_kit_billing, :everypay_req_options, options)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :everypay_req_options)
      Settings.update_setting("billing_everypay_enabled", "false")
    end)
  end

  describe "a charge whose process died" do
    setup :everypay

    test "is announced as past due when the daily run takes it up, once" do
      subscription = subscription!(provider: "everypay")
      Req.Test.stub(__MODULE__, fn _conn -> raise "the process died here" end)
      assert_raise RuntimeError, fn -> renew(subscription) end
      assert events() == []

      age_charge(subscription)

      capture_log(fn -> SubscriptionCharge.take_up_abandoned_charges() end)
      assert events() == [{"active", "past_due"}]

      capture_log(fn -> SubscriptionCharge.take_up_abandoned_charges() end)
      assert events() == []
    end
  end

  describe "a sign-up" do
    setup do
      user = fixture_user()

      %{
        user: user,
        attrs: %{subscription_type_uuid: plan!().uuid, payment_method_uuid: card!(user).uuid}
      }
    end

    defp sign_up(%{user: user, attrs: attrs}) do
      {result, _log} = with_log(fn -> Billing.create_subscription(user.uuid, attrs) end)
      result
    end

    # Runs `fun` once, right after the first `ending` ("commit", "rollback") of a
    # transaction at which `reached?` holds.
    defp after_transaction(ending, reached?, fun) do
      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler,
        [:phoenix_kit_billing, :test, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if query == ending and self() == test_pid and reached?.() do
            :telemetry.detach(handler)
            fun.()
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp past_due?(user),
      do: match?(%{status: "past_due"}, Repo.get_by(Subscription, user_uuid: user.uuid))

    test "is announced as created alone, its first payment included", context do
      approve()

      assert {:ok, _} = sign_up(context)
      assert events() == [:subscription_created]
    end

    test "is announced so when the webhook paid it before the charge failed", context do
      fail(fn -> charge_webhook(context.user) end)

      assert {:ok, %Subscription{status: "active"}} = sign_up(context)
      assert events() == [:subscription_created]
    end

    test "is active again, then created, when the webhook paid it after the past due", context do
      fail()

      after_transaction("commit", fn -> past_due?(context.user) end, fn ->
        charge_webhook(context.user)
      end)

      assert {:ok, %Subscription{status: "active"}} = sign_up(context)
      assert events() == [{"active", "past_due"}, {"past_due", "active"}, :subscription_created]
    end

    test "is announced as cancelled when the card is declined", context do
      decline()

      assert {:error, _} = sign_up(context)
      assert events() == [{"active", "cancelled"}, :subscription_cancelled]
    end

    test "is announced as past due when the charge did not get through", context do
      fail()

      assert {:error, {:first_charge_retrying, _}} = sign_up(context)
      assert events() == [{"active", "past_due"}]
    end

    test "a crash left unpaid is announced as renewed when the daily run charges it", context do
      approve(fn -> raise "the node went down" end)
      assert_raise RuntimeError, fn -> sign_up(context) end
      assert events() == []

      subscription = Repo.get_by!(Subscription, user_uuid: context.user.uuid)
      approve()

      # Not while the charge may still be running.
      assert {:snooze, _} = renew(subscription)
      assert events() == []

      age_charge(subscription)
      assert {:ok, _} = renew(subscription)
      assert events() == [:subscription_renewed]
    end
  end

  describe "a sign-up whose charge could not be noted" do
    setup :everypay

    # EveryPay gives no clear answer, and the invoice cannot be flagged for it.
    setup do
      Repo.query!("""
      CREATE FUNCTION pkb_test_no_note() RETURNS trigger AS $$
      BEGIN
        IF NEW.metadata->'payment_uncertain'->>'reason' <> ':charge_started' THEN
          RAISE EXCEPTION 'no note';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER pkb_test_no_note BEFORE UPDATE ON phoenix_kit_invoices
      FOR EACH ROW EXECUTE FUNCTION pkb_test_no_note()
      """)

      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{"payment_state" => "waiting_for_3ds_response"})
      end)

      user = fixture_user()

      attrs = %{
        subscription_type_uuid: plan!().uuid,
        payment_method_uuid: card!(user, "everypay").uuid
      }

      %{user: user, attrs: attrs}
    end

    test "is announced as past due", context do
      assert {:error, {:payment_uncertain, _}} = sign_up(context)
      assert events() == [{"active", "past_due"}]
    end

    test "is announced as created when the webhook paid it meanwhile", %{user: user} = context do
      after_transaction("rollback", fn -> true end, fn -> charge_webhook(user) end)

      assert {:ok, %Subscription{status: "active"}} = sign_up(context)
      assert events() == [:subscription_created]
    end
  end

  describe "a person's change" do
    test "a pause and a resume are announced once each" do
      subscription = subscription!()

      assert {:ok, paused} = Billing.pause_subscription(subscription)
      assert events() == [{"active", "paused"}]

      assert {:error, :subscription_not_pausable} = Billing.pause_subscription(paused)
      assert events() == []

      assert {:ok, _} = Billing.resume_subscription(paused)
      assert events() == [{"paused", "active"}]
    end

    test "a resume past the period's end is no renewal until its charge" do
      subscription = subscription!(status: "paused", current_period_end: in_seconds(-86_400))

      assert {:ok, resumed} = Billing.resume_subscription(subscription)
      assert events() == [{"paused", "active"}]

      approve()
      assert {:ok, _} = renew(resumed)
      assert events() == [:subscription_renewed]
    end

    test "an extension is announced as a renewal, a refused one not at all" do
      subscription = subscription!()

      assert {:ok, extended} = Billing.extend_subscription(subscription, 7)
      assert extended.current_period_start == subscription.current_period_start
      assert events() == [:subscription_renewed]

      # The struct is from before the extension.
      assert {:error, :subscription_changed} = Billing.extend_subscription(subscription, 7)
      assert events() == []
    end

    test "a cancellation now is a change of status as well" do
      for opts <- [[immediately: true], [immediately: true, if_unchanged: true]] do
        subscription = subscription!()

        assert {:ok, _} = Billing.cancel_subscription(subscription, opts)
        assert events() == [{"active", "cancelled"}, :subscription_cancelled]
      end
    end

    test "the old status is the stored one, whatever the struct shows" do
      subscription = subscription!()
      subscription |> Ecto.Changeset.change(status: "past_due") |> Repo.update!()

      assert {:ok, _} = Billing.cancel_subscription(subscription, immediately: true)
      assert events() == [{"past_due", "cancelled"}, :subscription_cancelled]

      # Cancelled again from the same struct: `:subscription_cancelled` as always, and
      # no change of status.
      assert {:ok, _} = Billing.cancel_subscription(subscription, immediately: true)
      assert events() == [:subscription_cancelled]
    end

    test "a cancellation at the period's end changes the status when the period is over" do
      subscription = subscription!()

      assert {:ok, cancelling} = Billing.cancel_subscription(subscription)
      assert events() == [:subscription_cancelled]

      assert {:ok, :period_not_over} = renew(cancelling)
      assert events() == []

      cancelling
      |> Ecto.Changeset.change(current_period_end: in_seconds(-60))
      |> Repo.update!()

      assert {:ok, _} = renew(cancelling)
      assert events() == [{"active", "cancelled"}, :subscription_cancelled]
    end

    test "taking a pending cancellation back moves neither the period nor the status" do
      subscription = subscription!(cancel_at_period_end: true)

      assert {:ok, _} = Billing.resume_subscription(subscription)
      assert events() == []
    end
  end

  describe "inside the caller's transaction" do
    test "a change that is rolled back is not announced, then or later" do
      subscription = subscription!()
      other = subscription!()

      Repo.transaction(fn ->
        {:ok, _} = Billing.pause_subscription(subscription)
        Repo.rollback(:changed_my_mind)
      end)

      Repo.transaction(fn ->
        {:ok, _} = SubscriptionCharge.mark_past_due(subscription)
        Repo.rollback(:changed_my_mind)
      end)

      assert stored(subscription).status == "active"
      assert events() == []

      # The next committed change of the same process announces itself only.
      assert {:ok, :skipped} = renew(past_due!())
      assert {:ok, _} = SubscriptionCharge.mark_past_due(other)
      assert_received {:subscription_status_changed, %{uuid: uuid}, "active", "past_due"}
      assert uuid == other.uuid
      assert events() == []
    end

    test "a committed one is announced by the caller, after the commit" do
      subscription = subscription!()

      {:ok, paused} =
        Repo.transaction(fn ->
          {:ok, paused} = Billing.pause_subscription(subscription)
          assert :ok = Events.broadcast_subscription_change(subscription, paused)
          paused
        end)

      assert events() == []

      assert :ok = Events.broadcast_subscription_change(subscription, paused)
      assert events() == [{"active", "paused"}]
    end
  end

  test "an event that cannot be sent is logged, not raised" do
    # No `user_uuid`: the subscriber's topic cannot be named.
    log =
      capture_log(fn ->
        assert :ok =
                 Events.broadcast_subscription_change(%{status: "active"}, %{status: "paused"})
      end)

    assert log =~ "a subscription event was not sent: KeyError"
  end
end
