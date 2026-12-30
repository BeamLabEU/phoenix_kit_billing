defmodule PhoenixKitBilling.SubscriptionChargeClaimTest do
  @moduledoc """
  A process can die between the provider taking the money and the commit: a deploy, a
  restart, an out-of-memory kill. Only Stripe answers a repeated charge with the same
  payment, so for the other providers the invoice is marked before the provider is
  asked. A mark left behind stops the next run from charging again, and an admin is
  asked to check the provider.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription}

  alias PhoenixKitBilling.WebhookProcessor

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  alias PhoenixKitBilling.Providers.Types.WebhookEventData

  @everypay ~w(enabled api_username api_secret account_name)
  @unsure "may have gone through"

  setup :note_marks

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Notifications.enable_system()
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_tax_enabled", "false")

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
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    # The first user is the Owner: the admin alerts have an audience.
    %{admin: fixture_user()}
  end

  # -- helpers ------------------------------------------------------------------

  # The test is sent the mark written for each request, at the moment the provider is
  # asked. The sandbox is one connection, so the invoice read from inside the charge's
  # transaction has the mark off already: every mark is noted as it is written instead.
  # That it is committed before the request is what the tests of a process that died
  # show.
  defp note_marks(_context) do
    Repo.query!("CREATE TEMP TABLE pkb_test_marks (n serial, mark jsonb)")

    Repo.query!("""
    CREATE FUNCTION pkb_test_note_mark() RETURNS trigger AS $$
    BEGIN
      IF NEW.metadata ? 'payment_uncertain' AND
         NEW.metadata->'payment_uncertain' IS DISTINCT FROM OLD.metadata->'payment_uncertain' THEN
        INSERT INTO pkb_test_marks (mark) VALUES (NEW.metadata->'payment_uncertain');
      END IF;
      RETURN NEW;
    END $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER pkb_test_note_mark AFTER UPDATE ON phoenix_kit_invoices
    FOR EACH ROW EXECUTE FUNCTION pkb_test_note_mark()
    """)

    :ok
  end

  # The mark written since the last request, if any.
  defp noted do
    %{rows: rows} = Repo.query!("SELECT mark FROM pkb_test_marks ORDER BY n DESC LIMIT 1")
    Repo.query!("DELETE FROM pkb_test_marks")

    case rows do
      [[mark]] -> mark
      [] -> nil
    end
  end

  defp provider(_subscription, answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:asked, noted()})
      answer.(conn)
    end)
  end

  defp settled(attrs \\ %{}) do
    fn conn ->
      Req.Test.json(
        conn,
        Map.merge(%{"payment_state" => "settled", "payment_reference" => "ep_ref_1"}, attrs)
      )
    end
  end

  defp stripe_succeeded do
    fn conn ->
      Req.Test.json(conn, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
    end
  end

  defp dies, do: fn _conn -> raise "the process died here" end

  defp asked(acc \\ []) do
    receive do
      {:asked, mark} -> asked(acc ++ [mark])
    after
      0 -> acc
    end
  end

  # Active, with its period about to end and nothing billed for it yet.
  defp due!(provider \\ "everypay") do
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
    stored = stored(subscription)

    perform_job(SubscriptionDunningWorker, %{
      subscription_uuid: stored.uuid,
      period_end: DateTime.to_iso8601(stored.current_period_end)
    })
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp invoice(subscription),
    do: Repo.one(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid))

  defp mark(subscription) do
    case invoice(subscription) do
      nil -> nil
      invoice -> Invoice.payment_uncertain(invoice)
    end
  end

  # A renewal whose process died while the provider was asked.
  defp died! do
    subscription = due!()
    provider(subscription, dies())
    capture_log(fn -> assert_raise RuntimeError, fn -> renew(subscription) end end)
    asked()
    subscription
  end

  defp age_mark(subscription) do
    invoice = invoice(subscription)
    hour_ago = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.to_iso8601()
    metadata = put_in(invoice.metadata, ["payment_uncertain", "at"], hour_ago)

    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  defp mark_of_first_invoice(subscription) do
    from(i in Invoice,
      where: i.subscription_uuid == ^subscription.uuid,
      order_by: [asc: i.inserted_at],
      limit: 1
    )
    |> Repo.one!()
    |> Invoice.payment_uncertain()
  end

  # A trial's subscription whose period has an invoice nothing was paid on.
  defp billed!(subscription) do
    {:ok, invoice} =
      Billing.create_invoice(stored(subscription).user_uuid, %{
        subscription_uuid: subscription.uuid,
        status: "sent",
        currency: "EUR",
        subtotal: Decimal.new("5.00"),
        total: Decimal.new("5.00"),
        line_items: [
          %{"name" => "Plan", "quantity" => 1, "unit_price" => "5.00", "total" => "5.00"}
        ],
        metadata: %{"period_end" => DateTime.to_iso8601(stored(subscription).current_period_end)}
      })

    invoice
  end

  defp signup! do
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
        provider: "everypay",
        provider_payment_method_id: "tok_first",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

    {type, user, method}
  end

  defp forbid_noting_a_doubt do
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
  end

  defp alerts(user) do
    {rows, _total} = Notifications.list_for_user(user.uuid)
    Enum.count(rows, &(&1.metadata["notification_text"] =~ @unsure))
  end

  # -- a charge that runs its course --------------------------------------------

  describe "a charge with a known outcome" do
    test "is marked while the provider is asked, and the mark goes with the payment" do
      subscription = due!()
      provider(subscription, settled())

      renew(subscription)

      assert [%{"reason" => ":charge_started", "provider" => "everypay"}] = asked()
      assert mark(subscription) == nil
      assert invoice(subscription).status == "paid"
    end

    test "loses the mark on a decline" do
      subscription = due!()
      provider(subscription, settled(%{"payment_state" => "failed"}))

      capture_log(fn -> renew(subscription) end)

      assert [%{}] = asked()
      assert mark(subscription) == nil
      assert stored(subscription).status == "past_due"
    end

    test "loses the mark when the charge is held for another currency" do
      subscription = due!()
      provider(subscription, settled(%{"currency" => "USD"}))

      capture_log(fn -> renew(subscription) end)

      assert [%{}] = asked()
      assert mark(subscription) == nil

      assert [%{"reason" => "currency_mismatch"}] =
               Invoice.unbooked_payments(invoice(subscription))
    end

    test "is marked at Stripe too, with the request to repeat" do
      subscription = due!("stripe")
      provider(subscription, stripe_succeeded())

      renew(subscription)

      assert [%{"reason" => ":charge_started", "request" => %{"amount" => "5.00"}}] = asked()
      assert mark(subscription) == nil
      assert invoice(subscription).status == "paid"
    end
  end

  # -- a process that dies ------------------------------------------------------

  describe "a process that died while the provider was asked" do
    test "leaves the mark, and a run soon after waits", %{admin: admin} do
      subscription = died!()
      provider(subscription, settled())

      assert %{"reason" => ":charge_started"} = mark(subscription)
      assert {:snooze, seconds} = renew(subscription)

      assert seconds > 0
      assert asked() == []
      assert stored(subscription).status == "active"
      assert alerts(admin) == 0
    end

    test "is taken up later as a charge that may have gone through", %{admin: admin} do
      subscription = died!()
      age_mark(subscription)
      provider(subscription, settled())

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      assert asked() == []
      assert stored(subscription).status == "past_due"
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert alerts(admin) == 1
    end

    test "after the admin checked, the retry charges once" do
      subscription = died!()
      age_mark(subscription)
      capture_log(fn -> renew(subscription) end)

      {:ok, _} = Billing.confirm_no_payment_taken(invoice(subscription))
      provider(subscription, settled())
      assert [%Oban.Job{args: args}] = all_enqueued(worker: SubscriptionDunningWorker)
      perform_job(SubscriptionDunningWorker, args)

      assert [_one] = asked()
      assert stored(subscription).status == "active"
    end

    test "on a dunning retry: waits, then asks an admin instead of ending it", %{admin: admin} do
      subscription = died!()

      # Past the attempts cap: a charge that may have gone through still ends nothing.
      subscription
      |> stored()
      |> Ecto.Changeset.change(status: "past_due", renewal_attempts: 9)
      |> Repo.update!()

      provider(subscription, settled())
      assert {:snooze, _} = dun(subscription)

      age_mark(subscription)
      capture_log(fn -> assert {:ok, :payment_uncertain} = dun(subscription) end)

      assert asked() == []
      assert stored(subscription).status == "past_due"
      assert %{"reason" => ":charge_interrupted"} = mark(subscription)
      assert alerts(admin) == 1
    end

    # The connection to the database can be gone by the time a slow provider answers.
    test "when a doubtful charge cannot be noted, the job does not fail and nothing repeats it",
         %{admin: admin} do
      subscription = due!()

      forbid_noting_a_doubt()

      provider(subscription, settled(%{"payment_state" => "waiting_for_3ds_response"}))

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      assert [_one] = asked()
      assert %{"reason" => ":charge_started"} = mark(subscription)
      assert alerts(admin) == 1

      assert {:snooze, _} = renew(subscription)
      assert asked() == []
    end

    test "when a taken charge cannot even be noted, the mark stays" do
      subscription = due!()

      Repo.query!("""
      CREATE FUNCTION pkb_test_no_hold() RETURNS trigger AS $$
      BEGIN
        IF NEW.metadata ? 'unbooked_payments' THEN RAISE EXCEPTION 'no hold'; END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER pkb_test_no_hold BEFORE UPDATE ON phoenix_kit_invoices
      FOR EACH ROW EXECUTE FUNCTION pkb_test_no_hold()
      """)

      provider(subscription, settled(%{"currency" => "USD"}))
      capture_log(fn -> renew(subscription) end)

      assert [_one] = asked()
      assert %{"reason" => ":charge_started"} = mark(subscription)

      capture_log(fn -> dun(subscription) end)
      assert asked() == []
    end
  end

  # -- what becomes of a mark ---------------------------------------------------

  describe "a mark on an invoice that was paid after all" do
    test "goes with the period moving on, and nobody is alerted", %{admin: admin} do
      subscription = died!()
      age_mark(subscription)

      subscription
      |> stored()
      |> Ecto.Changeset.change(status: "past_due")
      |> Repo.update!()

      {:ok, _paid} = Billing.mark_invoice_paid(invoice(subscription))
      provider(subscription, settled())

      dun(subscription)

      assert asked() == []
      assert stored(subscription).status == "active"
      assert mark_of_first_invoice(subscription) == nil
      assert alerts(admin) == 0
    end
  end

  describe "a mark whose card has since been changed or removed" do
    test "still names the provider that was asked" do
      subscription = died!()
      noted = mark(subscription)
      age_mark(subscription)
      aged = mark(subscription)

      subscription
      |> stored()
      |> Ecto.Changeset.change(payment_method_uuid: nil)
      |> Repo.update!()

      capture_log(fn -> assert {:ok, :payment_uncertain} = renew(subscription) end)

      assert %{"reason" => ":charge_interrupted", "provider" => "everypay"} =
               taken_up = mark(subscription)

      assert taken_up["id"] == noted["id"]
      assert taken_up["at"] == aged["at"]
    end
  end

  # A rollback of the caller's transaction would take the period's invoice and the
  # mark with it, and the next run would bill and charge the same period afresh.
  describe "a charge inside a caller's transaction" do
    test "run/2 refuses, with nothing written and the provider not asked" do
      subscription = due!()

      assert {:ok, {:error, :in_transaction}} =
               Repo.transaction(fn ->
                 SubscriptionCharge.run(subscription,
                   description: "Subscription renewal",
                   due?: fn _ -> true end,
                   declined: fn _, reason -> {:error, reason} end
                 )
               end)

      assert invoice(subscription) == nil
      assert asked() == []
    end

    test "first_charge/1 refuses and leaves the subscription as it was" do
      subscription = due!()

      assert {:ok, {:error, :in_transaction}} =
               Repo.transaction(fn -> SubscriptionCharge.first_charge(subscription) end)

      assert stored(subscription).status == "active"
      assert stored(subscription).renewal_attempts == subscription.renewal_attempts
      assert invoice(subscription) == nil
      assert asked() == []
    end
  end

  describe "the daily run and a mark nobody else would pick up" do
    test "hands it to an admin on a cancelled subscription", %{admin: admin} do
      subscription = died!()
      age_mark(subscription)
      noted = invoice(subscription)

      {:ok, _} = Billing.cancel_subscription(stored(subscription), immediately: true)
      # A void is refused while the charge may have gone through; an admin overrides.
      {:ok, _} = Billing.void_invoice(noted, nil, void_under_review: true)

      capture_log(fn -> perform_job(SubscriptionRenewalWorker, %{}) end)

      assert %{"reason" => ":charge_interrupted"} =
               Invoice.payment_uncertain(Repo.get!(Invoice, noted.uuid))

      assert stored(subscription).status == "cancelled"
      assert alerts(admin) == 1
      assert asked() == []
    end

    test "goes on past one it cannot take up", %{admin: admin} do
      [first, second] = [died!(), died!()]
      Enum.each([first, second], &age_mark/1)

      Repo.query!("""
      CREATE FUNCTION pkb_test_stuck() RETURNS trigger AS $$
      BEGIN
        IF OLD.uuid::text = '#{invoice(first).uuid}' THEN RAISE EXCEPTION 'stuck'; END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER pkb_test_stuck BEFORE UPDATE ON phoenix_kit_invoices
      FOR EACH ROW EXECUTE FUNCTION pkb_test_stuck()
      """)

      capture_log(fn -> SubscriptionCharge.take_up_abandoned_charges() end)

      assert %{"reason" => ":charge_started"} = mark(first)
      assert %{"reason" => ":charge_interrupted"} = mark(second)
      assert alerts(admin) == 1
    end

    test "leaves a fresh one alone", %{admin: admin} do
      subscription = died!()

      subscription
      |> stored()
      |> Ecto.Changeset.change(status: "paused")
      |> Repo.update!()

      capture_log(fn -> perform_job(SubscriptionRenewalWorker, %{}) end)

      assert %{"reason" => ":charge_started"} = mark(subscription)
      assert alerts(admin) == 0
    end
  end

  describe "handing a mark over" do
    test "never charges, mark or no mark" do
      subscription = died!()
      noted = invoice(subscription)

      assert SubscriptionCharge.take_up_charge(noted) == :charge_in_progress

      noted
      |> Ecto.Changeset.change(metadata: Map.delete(noted.metadata, "payment_uncertain"))
      |> Repo.update!()

      provider(subscription, settled())
      assert SubscriptionCharge.take_up_charge(invoice(subscription)) == :none
      assert asked() == []
    end

    test "is refused to the admin while the charge may still be running" do
      subscription = died!()

      assert {:error, :subscription_busy} =
               Billing.confirm_no_payment_taken(invoice(subscription))

      assert %{"reason" => ":charge_started"} = mark(subscription)

      age_mark(subscription)
      assert {:ok, _} = Billing.confirm_no_payment_taken(invoice(subscription))
      assert mark(subscription) == nil
    end
  end

  describe "a first charge" do
    test "is marked like any other" do
      {type, user, method} = signup!()
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, {:asked, noted()})
        settled().(conn)
      end)

      {:ok, subscription} =
        Billing.create_subscription(user.uuid, %{
          subscription_type_uuid: type.uuid,
          payment_method_uuid: method.uuid
        })

      assert [%{"reason" => ":charge_started"}] = asked()
      assert mark(subscription) == nil
    end

    # The form leads away from itself on this shape; a second Create would charge again.
    test "that may have gone through and cannot be noted says so as the others do" do
      {type, user, method} = signup!()
      forbid_noting_a_doubt()
      Req.Test.stub(__MODULE__, settled(%{"payment_state" => "waiting_for_3ds_response"}))

      capture_log(fn ->
        assert {:error, {:payment_uncertain, _}} =
                 Billing.create_subscription(user.uuid, %{
                   subscription_type_uuid: type.uuid,
                   payment_method_uuid: method.uuid
                 })
      end)
    end
  end

  test "a mark that cannot be taken off after a hold stops the next charge" do
    subscription = due!()

    Repo.query!("""
    CREATE FUNCTION pkb_test_no_release() RETURNS trigger AS $$
    BEGIN
      IF OLD.metadata ? 'unbooked_payments' AND NOT NEW.metadata ? 'payment_uncertain' THEN
        RAISE EXCEPTION 'no release';
      END IF;
      RETURN NEW;
    END $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER pkb_test_no_release BEFORE UPDATE ON phoenix_kit_invoices
    FOR EACH ROW EXECUTE FUNCTION pkb_test_no_release()
    """)

    provider(subscription, settled(%{"currency" => "USD"}))

    capture_log(fn ->
      assert {:ok, %Subscription{status: "past_due"}} = renew(subscription)
    end)

    assert %{"reason" => ":charge_started"} = mark(subscription)
    assert [_one] = asked()

    capture_log(fn -> dun(subscription) end)
    assert asked() == []
  end

  # A provider redelivers what was not answered with a 2xx: the failed event must be
  # taken up again, not dropped as a duplicate.
  test "a webhook the database could not take is processed when it comes again" do
    subscription = due!()
    provider(subscription, fn conn -> Req.Test.json(conn, %{}) end)
    noted = billed!(subscription)

    event = %WebhookEventData{
      provider: :stripe,
      event_id: "evt_busy",
      type: "checkout.completed",
      data: %{
        mode: "payment",
        invoice_uuid: noted.uuid,
        payment_status: "paid",
        amount_total: 500,
        currency: "eur",
        charge_id: "ch_busy",
        session_id: "cs_busy"
      }
    }

    Repo.query!(
      "ALTER TABLE phoenix_kit_transactions ADD CONSTRAINT pkb_test_down CHECK (false) NOT VALID"
    )

    capture_log(fn -> assert {:error, _} = WebhookProcessor.process(event) end)

    Repo.query!("ALTER TABLE phoenix_kit_transactions DROP CONSTRAINT pkb_test_down")
    capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end)

    assert Repo.get!(Invoice, noted.uuid).status == "paid"
  end

  describe "the limits" do
    test "the providers' requests fit in the charge, and the charge in the wait" do
      assert %{transaction_ms: transaction, abandoned_after_s: abandoned} =
               SubscriptionCharge.charge_limits()

      assert transaction > 150_000
      assert abandoned * 1000 > transaction
    end

    test "the charge's transaction is given that limit" do
      {:ok, ast} =
        "lib/phoenix_kit_billing/workers/subscription_charge.ex"
        |> File.read!()
        |> Code.string_to_quoted()

      {_, given?} =
        Macro.prewalk(ast, false, fn
          {{:., _, [{:repo, _, _}, :transaction]}, _,
           [_fun, [timeout: {:@, _, [{:charge_timeout_ms, _, _}]}]]} = node,
          _ ->
            {node, true}

          node, found ->
            {node, found}
        end)

      assert given?
    end
  end
end
