defmodule PhoenixKitBilling.SubscriptionUnrecordedChargeTest do
  @moduledoc """
  A card charged for a subscription whose payment then could not be written to the
  ledger. The money is taken, so the invoice keeps the charge for an admin, who is told
  so; nothing charges or ends the subscription meanwhile, and once the admin dealt
  with it the next charge is a new one.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription, Transaction}

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  @taken "taken but could not be recorded"

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Notifications.enable_system()
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Settings.update_setting("billing_paypal_enabled", "true")
    Settings.update_setting("billing_paypal_client_id", "client")
    Settings.update_setting("billing_paypal_client_secret", "secret")
    Settings.update_setting("billing_tax_enabled", "false")

    for key <- [:stripe_req_options, :paypal_req_options] do
      Application.put_env(:phoenix_kit_billing, key, plug: {Req.Test, __MODULE__})
    end

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Application.delete_env(:phoenix_kit_billing, :paypal_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
      Settings.update_setting("billing_paypal_enabled", "false")
      Settings.update_setting("billing_paypal_client_id", "")
      Settings.update_setting("billing_paypal_client_secret", "")
    end)

    # The first user is the Owner: the admin alerts have an audience.
    %{admin: fixture_user()}
  end

  # -- helpers ------------------------------------------------------------------

  # Stripe takes the money; `during` runs while it is asked, inside the charge's
  # transaction.
  defp approve(during \\ fn -> :ok end) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:charge, Plug.Conn.get_req_header(conn, "idempotency-key")})
      during.()
      Req.Test.json(conn, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
    end)
  end

  defp decline do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(402)
      |> Req.Test.json(%{"error" => %{"code" => "card_declined", "message" => "Declined"}})
    end)
  end

  # The ledger refuses a payment for an invoice voided while the provider was asked. The
  # void is rolled back with the charge's transaction.
  defp approve_and_refuse_booking(subscription) do
    approve(fn ->
      Repo.update_all(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid),
        set: [status: "void"]
      )
    end)
  end

  # The ledger raises instead of refusing.
  defp break_ledger! do
    Repo.query!(
      "ALTER TABLE phoenix_kit_transactions ADD CONSTRAINT pkb_test_boom CHECK (false) NOT VALID"
    )
  end

  # Nothing can be kept on the invoice either.
  defp break_holding! do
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
  end

  defp keys(acc \\ []) do
    receive do
      {:charge, key} -> keys(acc ++ [key])
    after
      0 -> acc
    end
  end

  # Active, with its period about to end and nothing billed for it yet.
  defp due!(provider \\ "stripe") do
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

  defp invoice(subscription) do
    Repo.one!(from(i in Invoice, where: i.subscription_uuid == ^subscription.uuid))
  end

  defp held(subscription), do: Invoice.unbooked_payments(invoice(subscription))

  defp ledger(subscription) do
    uuid = invoice(subscription).uuid
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^uuid))
  end

  defp texts(user) do
    {rows, _total} = Notifications.list_for_user(user.uuid)
    Enum.map(rows, & &1.metadata["notification_text"])
  end

  # Renewed, charged, and the ledger refused the payment.
  defp unrecorded! do
    subscription = due!()
    approve_and_refuse_booking(subscription)
    capture_log(fn -> renew(subscription) end)
    subscription
  end

  # The webhook's booking of the charge.
  defp book_by_webhook(subscription, attrs \\ %{}) do
    Billing.record_payment(
      invoice(subscription),
      Map.merge(
        %{
          amount: Decimal.new("5.00"),
          payment_method: "stripe",
          provider_transaction_id: "ch_1",
          provider_data: %{payment_intent_id: "pi_1"}
        },
        attrs
      ),
      nil
    )
  end

  # -- the hold -----------------------------------------------------------------

  describe "a charge the ledger refused" do
    test "is held on the invoice and the admins are told the money was taken",
         %{admin: admin} do
      subscription = unrecorded!()

      assert [
               %{
                 "reason" => "not_recorded",
                 "provider" => "stripe",
                 "charge_id" => "ch_1",
                 "payment_intent_id" => "pi_1",
                 "amount" => "5.00",
                 "currency" => "EUR"
               }
             ] = held(subscription)

      assert invoice(subscription).status == "sent"
      assert Invoice.payment_under_review?(invoice(subscription))
      assert stored(subscription).status == "past_due"
      assert Enum.any?(texts(admin), &(&1 =~ @taken))
      refute Enum.any?(texts(admin), &(&1 =~ "Payment failed"))
    end

    test "is held the same way when booking it raises, and the job does not fail",
         %{admin: admin} do
      subscription = due!()
      break_ledger!()
      approve()

      log = capture_log(fn -> assert {:ok, _} = renew(subscription) end)

      # Nothing else says why: the raise is caught.
      assert log =~ "failed to record it: {:raised, "
      assert [_one] = keys()
      assert [%{"reason" => "not_recorded", "charge_id" => "ch_1"}] = held(subscription)
      assert stored(subscription).status == "past_due"
      assert Enum.any?(texts(admin), &(&1 =~ @taken))
    end

    test "when the hold cannot be written either, the job still does not fail" do
      subscription = due!()
      break_holding!()
      approve_and_refuse_booking(subscription)

      log = capture_log(fn -> assert {:ok, _} = renew(subscription) end)

      assert log =~ "ch_1"
      assert [_one] = keys()
      assert stored(subscription).status == "past_due"
    end

    test "is not charged again, nor the subscription ended, while it waits" do
      subscription = unrecorded!()
      keys()
      approve()

      capture_log(fn -> assert {:ok, :payment_under_review} = dun(subscription) end)

      assert keys() == []
      assert stored(subscription).status == "past_due"
    end

    test "of PayPal is held by the one id it reports" do
      subscription = due!("paypal")

      Req.Test.stub(__MODULE__, fn conn ->
        cond do
          conn.request_path =~ "oauth2/token" ->
            Req.Test.json(conn, %{"access_token" => "token"})

          String.ends_with?(conn.request_path, "/capture") ->
            Req.Test.json(conn, %{"id" => "CAPTURE1", "status" => "COMPLETED"})

          true ->
            Req.Test.json(conn, %{"id" => "ORDER1", "status" => "CREATED"})
        end
      end)

      break_ledger!()
      capture_log(fn -> renew(subscription) end)

      assert [%{"provider" => "paypal", "charge_id" => "CAPTURE1", "currency" => "EUR"}] =
               held(subscription)
    end
  end

  # -- after the admin ----------------------------------------------------------

  describe "once the admin dealt with it" do
    test "a retry is queued and charges under a new key, not the refunded one" do
      subscription = due!()
      decline()
      capture_log(fn -> renew(subscription) end)

      # The unrecorded charge is the dunning retry's, which counts no attempt for it.
      approve_and_refuse_booking(subscription)
      capture_log(fn -> dun(subscription) end)
      [refunded_key] = keys()
      Repo.delete_all(Oban.Job)

      {:ok, _} = Billing.resolve_unbooked_payment(invoice(subscription), 0)
      assert [%Oban.Job{args: args}] = all_enqueued(worker: SubscriptionDunningWorker)

      approve()
      capture_log(fn -> perform_job(SubscriptionDunningWorker, args) end)

      assert [new_key] = keys()
      refute new_key == refunded_key
      assert stored(subscription).status == "active"
    end

    test "after it was recorded by hand, the period moves on without a charge" do
      subscription = unrecorded!()
      keys()
      period_end = stored(subscription).current_period_end

      {:ok, _} =
        Billing.record_payment(invoice(subscription), %{amount: Decimal.new("5.00")}, nil)

      {:ok, _} = Billing.resolve_unbooked_payment(invoice(subscription), 0)
      approve()
      capture_log(fn -> dun(subscription) end)

      assert keys() == []
      assert stored(subscription).status == "active"
      assert DateTime.compare(stored(subscription).current_period_end, period_end) == :gt
    end
  end

  describe "the provider's webhook booking the held charge" do
    test "closes the entry: nothing is left to refund or book again" do
      subscription = unrecorded!()

      {:ok, _} = book_by_webhook(subscription)

      assert [%{"resolved_at" => at, "resolution" => "booked"}] = held(subscription)
      assert is_binary(at)
      assert invoice(subscription).status == "paid"
      assert [_one] = ledger(subscription)
    end

    test "of another amount, method or charge leaves the entry open" do
      subscription = unrecorded!()

      {:ok, _} = book_by_webhook(subscription, %{amount: Decimal.new("1.00")})

      {:ok, _} =
        book_by_webhook(subscription, %{amount: Decimal.new("1.00"), payment_method: "bank"})

      {:ok, _} =
        book_by_webhook(subscription, %{
          amount: Decimal.new("3.00"),
          provider_transaction_id: "ch_other",
          provider_data: %{}
        })

      assert [entry] = held(subscription)
      refute entry["resolved_at"]
    end

    test "before the job marks the subscription past due: the period moves on instead" do
      subscription = due!()
      decline()
      capture_log(fn -> renew(subscription) end)
      subscription |> stored() |> Ecto.Changeset.change(status: "active") |> Repo.update!()
      read = stored(subscription)
      {:ok, _} = book_by_webhook(subscription)

      {:ok, marked} = SubscriptionCharge.mark_past_due(read, also_paused: true)

      assert marked.status == "active"
      assert DateTime.compare(marked.current_period_end, read.current_period_end) == :gt
    end

    test "before the job marks a paused one: it stays paused" do
      subscription = due!()
      decline()
      capture_log(fn -> renew(subscription) end)
      subscription |> stored() |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
      read = stored(subscription)
      {:ok, _} = book_by_webhook(subscription)

      {:ok, marked} = SubscriptionCharge.mark_past_due(read, also_paused: true)

      assert marked.status == "paused"
    end
  end

  describe "a subscription without a plan" do
    test "with a paid period is past due, and the renewal does not crash" do
      subscription = due!()
      decline()
      capture_log(fn -> renew(subscription) end)

      # A period invoice from before the length was stored, and the plan deleted since.
      noted = invoice(subscription)

      noted
      |> Ecto.Changeset.change(metadata: Map.drop(noted.metadata, ["interval", "interval_count"]))
      |> Repo.update!()

      {:ok, _} = book_by_webhook(subscription)

      subscription
      |> stored()
      |> Ecto.Changeset.change(status: "active", subscription_type_uuid: nil)
      |> Repo.update!()

      period_end = stored(subscription).current_period_end

      capture_log(fn -> assert {:ok, _} = renew(subscription) end)

      assert stored(subscription).status == "past_due"
      assert stored(subscription).current_period_end == period_end
    end
  end

  describe "a first charge the webhook booked before the job was done with it" do
    test "succeeds, with no retry queued" do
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
          provider: "stripe",
          provider_payment_method_id: "pm_first",
          provider_customer_id: "cus_1",
          user_uuid: user.uuid,
          status: "active"
        })
        |> Repo.insert()

      # The provider answers with an error after the webhook has booked the payment.
      Req.Test.stub(__MODULE__, fn conn ->
        noted = Repo.one!(from(i in Invoice, where: i.user_uuid == ^user.uuid))

        {:ok, _} =
          Billing.record_payment(
            noted,
            %{
              amount: Decimal.new("5.00"),
              payment_method: "stripe",
              provider_transaction_id: "ch_1"
            },
            nil
          )

        conn
        |> Plug.Conn.put_status(500)
        |> Req.Test.json(%{"error" => %{"type" => "api_error", "message" => "Oops"}})
      end)

      capture_log(fn ->
        assert {:ok, %Subscription{status: "active"}} =
                 Billing.create_subscription(user.uuid, %{
                   subscription_type_uuid: type.uuid,
                   payment_method_uuid: method.uuid
                 })
      end)

      assert all_enqueued(worker: SubscriptionDunningWorker) == []
    end
  end

  # -- charges that are recorded are asked for as before ------------------------

  test "a second payment that was dealt with does not move the key" do
    subscription = due!()
    decline()
    capture_log(fn -> renew(subscription) end)
    noted = invoice(subscription)

    {:ok, _} =
      Billing.record_unbooked_payment(
        noted,
        %{
          provider: "stripe",
          charge_id: "ch_other",
          amount: Decimal.new("5.00"),
          currency: "EUR"
        },
        "second_payment"
      )

    {:ok, _} = Billing.resolve_unbooked_payment(invoice(subscription), 0)
    Repo.delete_all(Oban.Job)
    approve()
    capture_log(fn -> dun(subscription) end)

    assert keys() == [["#{noted.uuid}-1"]]
  end

  # A retry after a lost connection has to carry the key of the attempt, or Stripe takes
  # the money twice.
  test "an entry nobody dealt with yet does not move the key" do
    subscription = due!()
    decline()
    capture_log(fn -> renew(subscription) end)
    noted = invoice(subscription)

    {:ok, _} =
      Billing.record_unbooked_payment(
        noted,
        %{
          provider: "stripe",
          charge_id: "ch_other",
          amount: Decimal.new("5.00"),
          currency: "EUR"
        },
        "second_payment"
      )

    approve()
    capture_log(fn -> dun(subscription) end)

    assert keys() == [["#{noted.uuid}-1"]]
  end

  test "a charge with nothing held keeps its idempotency key" do
    subscription = due!()
    decline()
    capture_log(fn -> renew(subscription) end)
    uuid = invoice(subscription).uuid

    approve()
    capture_log(fn -> dun(subscription) end)
    assert keys() == [["#{uuid}-1"]]

    other = due!()
    approve()
    capture_log(fn -> renew(other) end)
    other_uuid = invoice(other).uuid
    assert keys() == [["#{other_uuid}-0"]]
    assert held(other) == []
    assert stored(other).status == "active"
  end
end
