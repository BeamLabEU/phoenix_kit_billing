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

  alias PhoenixKitBilling.Workers.{SubscriptionDunningWorker, SubscriptionRenewalWorker}

  @everypay ~w(enabled api_username api_secret account_name)
  @unsure "may have gone through"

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

  # What the invoice carried when the provider was asked is sent to the test.
  defp provider(subscription, answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:asked, mark(subscription)})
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

    test "carries no mark at Stripe, which answers a repeat with the same payment" do
      subscription = due!("stripe")
      provider(subscription, stripe_succeeded())

      renew(subscription)

      assert asked() == [nil]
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
end
