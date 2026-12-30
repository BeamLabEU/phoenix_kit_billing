defmodule PhoenixKitBilling.SubscriptionInvoiceNoticeTest do
  @moduledoc """
  A subscription with no card is renewed by invoice: the customer is told of it once,
  with a link they can pay at. A card that was charged or declined is not their news.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Notifications.Prefs
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  alias PhoenixKitBilling.{
    Invoice,
    InvoiceLinks,
    Paths,
    PaymentMethod,
    Subscription
  }

  alias PhoenixKitBilling.Notifications, as: BillingNotifications
  alias PhoenixKitBilling.Workers.{SubscriptionDunningWorker, SubscriptionRenewalWorker}

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Notifications.enable_system()
    Settings.update_setting("billing_tax_enabled", "false")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})
    Application.put_env(:phoenix_kit_billing, :invoice_link_secret, String.duplicate("k", 64))

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :invoice_link_secret)
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    # The first user is the Owner: the customer below is only a customer.
    %{admin: fixture_user(), user: confirm!(fixture_user())}
  end

  defp confirm!(user) do
    user
    |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update!()
  end

  defp provider(status, body) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  # Due within the hour, with no card unless `fields` name one.
  defp due!(user, fields \\ []) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        trial_days: 30
      })

    changes = Keyword.merge([status: "active", current_period_end: in_seconds(3600)], fields)
    subscription |> Ecto.Changeset.change(Map.new(changes)) |> Repo.update!()
  end

  defp card!(user, status \\ "active") do
    {:ok, method} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: "stripe",
        provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: status
      })
      |> Repo.insert()

    method
  end

  defp in_seconds(seconds) do
    DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.truncate(:second)
  end

  defp perform(worker, subscription) do
    {result, _log} =
      with_log(fn ->
        worker.perform(%Oban.Job{args: %{"subscription_uuid" => subscription.uuid}})
      end)

    result
  end

  defp renew(subscription), do: perform(SubscriptionRenewalWorker, subscription)
  defp dun(subscription), do: perform(SubscriptionDunningWorker, subscription)

  defp invoice(subscription), do: Repo.get_by!(Invoice, subscription_uuid: subscription.uuid)
  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  # What the customer was told of their invoices to pay.
  defp told(user), do: notices(user, "is ready")

  # A person's notifications that say `part`, as {text, link}.
  defp notices(user, part) do
    {rows, _total} = Notifications.list_for_user(user.uuid)

    for %{metadata: %{"notification_text" => text} = metadata} <- rows,
        text =~ part,
        do: {text, metadata["notification_link"]}
  end

  # The invoice whose payment page `link` is.
  defp invoice_at(link) do
    assert [_path, token] = String.split(link, "/billing/pay/")
    InvoiceLinks.invoice_from_token(token)
  end

  describe "a renewal with no card" do
    test "tells the customer of the invoice once, with a link to pay it", %{user: user} do
      subscription = due!(user)

      assert {:ok, %Subscription{status: "past_due"}} = renew(subscription)

      invoice = invoice(subscription)
      assert [{text, link}] = told(user)
      assert text == "Invoice #{invoice.invoice_number} is ready — 5.00 EUR"

      # The page of that invoice, which takes a payment for it.
      assert %Invoice{} = opened = invoice_at(link)
      assert opened.uuid == invoice.uuid
      assert Invoice.payable?(opened)
    end

    test "tells the billing operators too, as when an invoice is sent by hand", context do
      subscription = due!(context.user)
      assert {:ok, _} = renew(subscription)

      assert [_one] = notices(context.admin, "#{invoice(subscription).invoice_number} issued")
    end

    test "tells it of a trial that is over", %{user: user} do
      assert {:ok, _} =
               user |> due!(status: "trialing", current_period_end: in_seconds(-60)) |> renew()

      assert [_once] = told(user)
    end

    test "says nothing when the job runs again, nor when dunning does", %{user: user} do
      subscription = due!(user)
      assert {:ok, _} = renew(subscription)
      assert [_once] = told(user)

      assert {:ok, :skipped} = renew(subscription)
      assert {:ok, :no_payment_method} = dun(subscription)
      assert {:ok, :no_payment_method} = dun(subscription)
      assert [_still_once] = told(user)

      # The end of it as well.
      stored(subscription)
      |> Ecto.Changeset.change(grace_period_end: in_seconds(-60))
      |> Repo.update!()

      assert {:ok, %Subscription{status: "cancelled"}} = dun(subscription)
      assert [_still_once] = told(user)
    end

    test "is told of the next period's invoice as well", %{user: user} do
      subscription = due!(user)
      assert {:ok, _} = renew(subscription)
      assert {:ok, _} = subscription |> invoice() |> Billing.mark_invoice_paid()
      assert {:ok, %Subscription{status: "active"} = next} = dun(subscription)

      # Another end than the first period's, or it is the same period.
      next |> Ecto.Changeset.change(current_period_end: in_seconds(7200)) |> Repo.update!()
      assert {:ok, %Subscription{status: "past_due"}} = renew(next)
      assert [_second, _first] = told(user)
    end

    test "does not tell an account that is not confirmed" do
      user = fixture_user() |> Ecto.Changeset.change(confirmed_at: nil) |> Repo.update!()

      assert {:ok, %Subscription{status: "past_due"}} = user |> due!() |> renew()
      assert told(user) == []
    end

    test "respects the customer's own preference", %{admin: admin, user: user} do
      {:ok, _user} = Prefs.merge(user, %{"billing.your_billing" => false})

      subscription = due!(user)
      assert {:ok, %Subscription{status: "past_due"}} = renew(subscription)

      assert told(user) == []
      # Sent all the same: the operators have theirs.
      assert [_theirs] = notices(admin, "#{invoice(subscription).invoice_number} issued")
    end

    test "is renewed all the same when notifications fail", %{user: user} do
      Repo.query!("ALTER TABLE phoenix_kit_notifications RENAME TO pkb_test_no_notifications")
      subscription = due!(user)

      assert {:ok, %Subscription{status: "past_due"}} = renew(subscription)
      assert invoice(subscription).status == "sent"
      assert [_retry] = all_enqueued(worker: SubscriptionDunningWorker)
    end
  end

  describe "a renewal with a card" do
    test "that is charged says nothing of an invoice to pay", %{user: user} do
      provider(200, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})

      assert {:ok, %Subscription{status: "active"}} =
               user |> due!(payment_method_uuid: card!(user).uuid) |> renew()

      assert told(user) == []
    end

    test "that is declined tells the customer nothing", %{user: user} do
      provider(402, %{"error" => %{"code" => "card_declined", "message" => "Declined"}})

      assert {:ok, %Subscription{status: "past_due"}} =
               user |> due!(payment_method_uuid: card!(user).uuid) |> renew()

      assert told(user) == []
    end

    test "that is out of use tells the customer nothing", %{user: user} do
      assert {:ok, %Subscription{status: "past_due"}} =
               user |> due!(payment_method_uuid: card!(user, "expired").uuid) |> renew()

      assert told(user) == []
    end
  end

  describe "the customer's link" do
    test "of an order's invoice is still the orders page, which lists it", %{user: user} do
      {:ok, order} =
        Billing.create_order(user, %{
          line_items: [
            %{"name" => "Item", "quantity" => 1, "unit_price" => "5.00", "total" => "5.00"}
          ],
          subtotal: Decimal.new("5.00"),
          total: Decimal.new("5.00"),
          currency: "EUR",
          billing_snapshot: %{"email" => user.email}
        })

      {:ok, invoice} = Billing.create_invoice_from_order(order)

      assert :ok = BillingNotifications.invoice_issued(invoice)
      assert [{_text, link}] = told(user)
      assert link == Paths.user_orders()
    end

    test "of a subscription's paid invoice shows it as paid", %{user: user} do
      provider(200, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
      subscription = due!(user, payment_method_uuid: card!(user).uuid)
      assert {:ok, %Subscription{status: "active"}} = renew(subscription)

      assert [{_text, link}] = notices(user, "We received your payment")
      assert %Invoice{status: "paid"} = opened = invoice_at(link)
      assert opened.uuid == invoice(subscription).uuid
    end

    test "is the orders page where links cannot be signed", %{user: user} do
      assert {:ok, _} = user |> due!() |> renew()
      invoice = Repo.get_by!(Invoice, user_uuid: user.uuid)
      Repo.delete_all(PhoenixKit.Notifications.Notification)

      Application.delete_env(:phoenix_kit_billing, :invoice_link_secret)
      refute InvoiceLinks.available?()

      assert :ok = BillingNotifications.invoice_issued(invoice)
      assert [{_text, link}] = told(user)
      assert link == Paths.user_orders()
    end
  end
end
