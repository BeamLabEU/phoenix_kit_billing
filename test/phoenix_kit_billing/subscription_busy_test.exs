defmodule PhoenixKitBilling.SubscriptionBusyTest do
  @moduledoc """
  A charge holds its subscription and invoice locked while the provider answers. An
  admin's action gives up after a few seconds instead of running into the database's
  timeout; jobs and webhooks wait. The sandbox shares one connection, so this leaves
  it (`:auto` mode), holds real row locks on a second one, and deletes what it
  committed. `async: false`: the mode is the whole run's.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitBilling, as: Billing

  alias PhoenixKitBilling.{
    Invoice,
    InvoiceLinks,
    LockWait,
    NumberSequence,
    Subscription,
    SubscriptionType,
    Transaction,
    WebhookEvent
  }

  alias PhoenixKitBilling.Providers.Types.WebhookEventData
  alias PhoenixKitBilling.Test.Repo
  alias PhoenixKitBilling.WebhookProcessor
  alias PhoenixKitBilling.Workers.SubscriptionCharge

  setup do
    Sandbox.mode(Repo, :auto)
    Application.put_env(:phoenix_kit_billing, :admin_lock_wait_ms, 200)

    {:ok, user} =
      Auth.register_user(%{
        "email" => "busy-#{System.unique_integer([:positive])}@example.com",
        "password" => "password1234567"
      })

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "busy-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR",
        trial_days: 14
      })

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid})

    # The invoices and payments made here take numbers: the counters go back after.
    counters = Repo.all(NumberSequence)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :admin_lock_wait_ms)
      invoices = from(i in Invoice, where: i.user_uuid == ^user.uuid, select: i.uuid)

      Repo.delete_all(from(t in Transaction, where: t.invoice_uuid in subquery(invoices)))
      Repo.delete_all(from(i in Invoice, where: i.user_uuid == ^user.uuid))
      Repo.delete_all(from(s in Subscription, where: s.uuid == ^subscription.uuid))
      Repo.delete_all(from(t in SubscriptionType, where: t.uuid == ^type.uuid))
      Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
      Repo.delete_all(from(e in WebhookEvent, where: e.event_id == "evt_wait"))
      Repo.delete_all(NumberSequence)

      Repo.insert_all(
        NumberSequence,
        Enum.map(counters, &Map.take(&1, [:scope, :year, :last_value, :updated_at]))
      )

      Sandbox.mode(Repo, :manual)
    end)

    %{user: user, type: type, subscription: Repo.get!(Subscription, subscription.uuid)}
  end

  defp invoice!(context, attrs \\ %{}) do
    {:ok, invoice} =
      Billing.create_invoice(
        context.user.uuid,
        Map.merge(
          %{
            subscription_uuid: context.subscription.uuid,
            status: "sent",
            currency: "EUR",
            subtotal: Decimal.new("5.00"),
            total: Decimal.new("5.00"),
            due_date: Date.add(Date.utc_today(), -1),
            line_items: [
              %{"name" => "Plan", "quantity" => 1, "unit_price" => "5.00", "total" => "5.00"}
            ]
          },
          attrs
        )
      )

    invoice
  end

  # Billing's own keys do not pass `Invoice.changeset/2`.
  defp mark!(invoice, metadata) do
    invoice
    |> Ecto.Changeset.change(metadata: Map.merge(invoice.metadata || %{}, metadata))
    |> Repo.update!()
  end

  # Runs `fun` while another connection holds the rows, as a charge does.
  defp holding(rows, fun) do
    test_pid = self()

    holder =
      Task.async(fn ->
        Repo.transaction(
          fn ->
            Enum.each(rows, fn %schema{uuid: uuid} ->
              schema |> where([r], r.uuid == ^uuid) |> lock("FOR UPDATE") |> Repo.one!()
            end)

            send(test_pid, :held)

            receive do
              :release -> :ok
            end
          end,
          timeout: 30_000
        )
      end)

    assert_receive :held, 5_000

    try do
      fun.(fn -> send(holder.pid, :release) end)
    after
      send(holder.pid, :release)
      Task.await(holder, 10_000)
    end
  end

  test "an action on the subscription answers that it is busy and writes nothing", context do
    %{subscription: subscription, type: type} = context
    {:ok, _} = Billing.update_subscription_type(type, %{price: Decimal.new("7.00")})

    actions = [
      pause: fn -> Billing.pause_subscription(subscription) end,
      resume: fn -> Billing.resume_subscription(subscription) end,
      cancel: fn -> Billing.cancel_subscription(subscription, if_unchanged: true) end,
      extend: fn -> Billing.extend_subscription(subscription, 30) end,
      save: fn -> Billing.update_subscription(subscription, %{metadata: %{"note" => "x"}}) end,
      change_type: fn -> Billing.change_subscription_type(subscription, type.uuid) end,
      apply_price: fn -> Billing.apply_plan_price(type) end
    ]

    holding([subscription], fn _release ->
      for {name, action} <- actions do
        assert {name, LockWait.short(action)} == {name, {:error, :subscription_busy}}
      end
    end)

    assert Repo.get!(Subscription, subscription.uuid) == subscription
  end

  # A refund at the provider waits for the invoice before anything is sent: not as
  # long as the database would let it.
  test "a refund at the provider answers that the invoice is busy and sends nothing", context do
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "x")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :requested)
      Req.Test.json(conn, %{})
    end)

    invoice = invoice!(context)

    {:ok, _} =
      Billing.record_payment(
        invoice,
        %{amount: "5.00", payment_method: "stripe", provider_transaction_id: "pi_busy"},
        nil
      )

    holding([invoice], fn _release ->
      assert Billing.refund_at_provider(Repo.get!(Invoice, invoice.uuid), %{amount: "1.00"}) ==
               {:error, :subscription_busy}
    end)

    refute_received :requested
    assert Repo.get!(Invoice, invoice.uuid).metadata["refund_pending"] == nil
  end

  test "an action on the invoice answers that it is busy and writes nothing", context do
    flag = %{
      "id" => "f1",
      "provider" => "everypay",
      "reason" => ":x",
      "at" => "2020-01-01T00:00:00Z"
    }

    held = %{"reason" => "exceeds_remaining", "amount" => "1.00", "currency" => "EUR"}

    invoice =
      mark!(invoice!(context), %{"payment_uncertain" => flag, "unbooked_payments" => [held]})

    before = Repo.get!(Invoice, invoice.uuid)

    actions = [
      record_payment: fn ->
        Billing.record_payment(
          before,
          %{amount: Decimal.new("5.00"), payment_method: "bank"},
          nil
        )
      end,
      mark_paid: fn -> Billing.mark_invoice_paid(before) end,
      void: fn -> Billing.void_invoice(before) end,
      send: fn -> Billing.send_invoice(before, send_email: false, to_email: "a@example.com") end,
      trash: fn -> Billing.trash_invoice(before) end,
      revoke_link: fn -> InvoiceLinks.revoke(before) end,
      clear_flag: fn -> Billing.confirm_no_payment_taken(before) end,
      resolve: fn -> Billing.resolve_unbooked_payment(before, 0) end
    ]

    holding([invoice], fn _release ->
      for {name, action} <- actions do
        assert {name, LockWait.short(action)} == {name, {:error, :subscription_busy}}
      end
    end)

    assert Repo.get!(Invoice, invoice.uuid) == before
  end

  test "a fresh mark is answered without waiting for the charge that holds it", context do
    mark = %{
      "id" => "f1",
      "provider" => "everypay",
      "reason" => ":charge_started",
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    invoice = mark!(invoice!(context), %{"payment_uncertain" => mark})

    holding([context.subscription, invoice], fn _release ->
      task = Task.async(fn -> SubscriptionCharge.take_up_charge(invoice) end)
      assert {:ok, :charge_in_progress} = Task.yield(task, 3_000) || Task.shutdown(task)
    end)
  end

  test "a write the database refuses is answered with its changeset", context do
    assert {:error, %Ecto.Changeset{}} =
             LockWait.short(fn ->
               Billing.update_subscription(context.subscription, %{
                 subscription_type_uuid: Ecto.UUID.generate()
               })
             end)
  end

  test "without the limit the same action waits its turn", %{subscription: subscription} do
    holding([subscription], fn release ->
      pause = Task.async(fn -> Billing.pause_subscription(subscription) end)
      assert Task.yield(pause, 600) == nil

      release.()
      assert {:ok, {:ok, %{status: "paused"}}} = Task.yield(pause, 5_000)
    end)
  end

  test "a provider's webhook that arrives during the charge waits and is booked", context do
    invoice = invoice!(context)

    event = %WebhookEventData{
      provider: :stripe,
      event_id: "evt_wait",
      type: "checkout.completed",
      data: %{
        mode: "payment",
        invoice_uuid: invoice.uuid,
        payment_status: "paid",
        amount_total: 500,
        currency: "eur",
        charge_id: "ch_wait",
        session_id: "cs_wait"
      }
    }

    capture_log(fn ->
      holding([invoice], fn release ->
        webhook = Task.async(fn -> WebhookProcessor.process(event) end)
        assert Task.yield(webhook, 600) == nil

        release.()
        assert {:ok, {:ok, _}} = Task.yield(webhook, 10_000)
      end)
    end)

    assert Repo.get!(Invoice, invoice.uuid).status == "paid"
  end

  test "the daily overdue mark steps over an invoice that is being charged", context do
    held = invoice!(context)
    free = invoice!(context)

    holding([held], fn _release ->
      task = Task.async(fn -> Billing.mark_overdue_invoices() end)
      assert {:ok, {:ok, count}} = Task.yield(task, 3_000) || Task.shutdown(task)
      assert count >= 1
    end)

    assert Repo.get!(Invoice, free.uuid).status == "overdue"
    assert Repo.get!(Invoice, held.uuid).status == "sent"
  end
end
