defmodule PhoenixKitBilling.CheckoutAnswerLateTest do
  @moduledoc """
  What is known about a checkout session can come late: the webhook of a payment after
  the session's own expiry, the provider's answer after an outage, the second session
  before word of the first. The money of one invoice is taken once all the same.

  The provider here keeps its sessions and counts what it took.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Notifications
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription, WebhookProcessor}

  alias PhoenixKitBilling.Workers.{
    SubscriptionCharge,
    SubscriptionDunningWorker,
    SubscriptionRenewalWorker
  }

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})

    start_supervised!(%{
      id: :provider,
      start:
        {Agent, :start_link,
         [fn -> %{sessions: %{}, taken: [], up?: true} end, [name: __MODULE__]]}
    })

    Notifications.enable_system()
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_tax_enabled", "false")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")

    Application.put_env(:phoenix_kit_billing, :stripe_req_options,
      plug: {Req.Test, __MODULE__},
      retry: false
    )

    Req.Test.stub(__MODULE__, &answer(&1, provider()))

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    # The first user is the Owner: the admin alerts have an audience.
    %{admin: fixture_user()}
  end

  # -- the provider ---------------------------------------------------------------

  defp provider, do: Agent.get(__MODULE__, & &1)
  defp provider(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))

  defp session!(id, status),
    do: Agent.update(__MODULE__, &put_in(&1, [:sessions, id], status))

  defp take!(what), do: Agent.update(__MODULE__, &%{&1 | taken: &1.taken ++ [what]})
  defp taken, do: provider().taken

  # The customer finishes the hosted page, while it is open.
  defp pay_page(id) do
    if provider().sessions[id] == "open" do
      session!(id, "complete")
      take!(id)
    end
  end

  defp answer(%{request_path: "/v1/payment_intents"} = conn, _provider) do
    take!("card")
    Req.Test.json(conn, %{"id" => "pi_1", "status" => "succeeded", "latest_charge" => "ch_1"})
  end

  defp answer(conn, %{up?: false}), do: Req.Test.transport_error(conn, :timeout)

  defp answer(%{request_path: "/v1/checkout/sessions"} = conn, %{sessions: sessions}) do
    id = "cs_#{map_size(sessions) + 1}"
    session!(id, "open")

    Req.Test.json(conn, %{
      "id" => id,
      "url" => "https://checkout.stripe.test/#{id}",
      "expires_at" => System.os_time(:second) + 86_400
    })
  end

  defp answer(%{request_path: "/v1/checkout/sessions/" <> rest} = conn, %{sessions: sessions}) do
    id = String.replace_suffix(rest, "/expire", "")

    case {conn.method, sessions[id]} do
      {_method, nil} ->
        conn
        |> Plug.Conn.put_status(404)
        |> Req.Test.json(%{"error" => %{"code" => "resource_missing"}})

      {"POST", "open"} ->
        session!(id, "expired")
        Req.Test.json(conn, %{"status" => "expired"})

      {"POST", _ended} ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => %{"type" => "invalid_request_error"}})

      {"GET", status} ->
        Req.Test.json(conn, %{"status" => status})
    end
  end

  # -- records --------------------------------------------------------------------

  defp stored(%Invoice{uuid: uuid}), do: Repo.get!(Invoice, uuid)
  defp stored(%Subscription{uuid: uuid}), do: Repo.get!(Subscription, uuid)

  defp flag(invoice), do: Invoice.payment_uncertain(stored(invoice))

  # An active subscription due within the hour, and the unpaid invoice of its period.
  defp due! do
    user = fixture_user()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    {:ok, card} =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: "stripe",
        provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert()

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        payment_method_uuid: card.uuid,
        trial_days: 30
      })

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription =
      subscription
      |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
      |> Repo.update!()

    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{
        subscription_uuid: subscription.uuid,
        currency: "EUR",
        status: "sent",
        due_date: Date.utc_today(),
        total: subscription.price,
        metadata: %{
          "period_end" => DateTime.to_iso8601(ends),
          "interval" => "month",
          "interval_count" => 1
        }
      })

    {subscription, invoice}
  end

  # The customer opens the payment page: the session's id, or what was refused.
  defp open_page(invoice) do
    quietly(fn ->
      case Billing.create_checkout_session(stored(invoice), :stripe,
             success_url: "https://x.test"
           ) do
        {:ok, "https://checkout.stripe.test/" <> id} -> id
        refused -> refused
      end
    end)
  end

  # As if the recorded session was made `days` earlier; its 24 hours moved with it.
  defp aged(invoice, days, opts \\ []) do
    current = stored(invoice)

    checkout =
      Map.new(current.metadata["checkout"], fn
        {key, value} when key in ["created_at", "expires_at"] ->
          {:ok, at, _} = DateTime.from_iso8601(value)
          {key, at |> DateTime.add(-days * 86_400) |> DateTime.to_iso8601()}

        other ->
          other
      end)

    checkout = if opts[:no_expiry], do: Map.delete(checkout, "expires_at"), else: checkout

    current
    |> Ecto.Changeset.change(metadata: Map.put(current.metadata, "checkout", checkout))
    |> Repo.update!()
  end

  defp renew(subscription) do
    quietly(fn ->
      SubscriptionRenewalWorker.perform(%Oban.Job{
        args: %{"subscription_uuid" => subscription.uuid}
      })
    end)
  end

  defp past_due!(subscription) do
    {:ok, _} = SubscriptionCharge.mark_past_due(subscription)
    stored(subscription)
  end

  defp dun(subscription) do
    current = stored(subscription)

    quietly(fn ->
      perform_job(SubscriptionDunningWorker, %{
        subscription_uuid: current.uuid,
        period_end: DateTime.to_iso8601(current.current_period_end)
      })
    end)
  end

  defp completed(invoice, session_id, payment_status) do
    quietly(fn ->
      WebhookProcessor.process(%{
        event_id: "evt_#{System.unique_integer([:positive])}",
        provider: :stripe,
        type: "checkout.completed",
        data: %{
          mode: "payment",
          invoice_uuid: invoice.uuid,
          session_id: session_id,
          payment_status: payment_status,
          amount_total: 500,
          currency: "eur",
          charge_id: nil,
          payment_intent_id: "pi_of_#{session_id}"
        }
      })
    end)
  end

  defp quietly(fun) do
    test_pid = self()
    capture_log(fn -> send(test_pid, {:result, fun.()}) end)
    assert_received {:result, result}
    result
  end

  # -- a session past its expiry --------------------------------------------------

  describe "a session past its own expiry" do
    test "that the customer paid through is not charged again" do
      {subscription, invoice} = due!()
      page = open_page(invoice)
      pay_page(page)
      aged(invoice, 2)

      assert {:ok, :payment_uncertain} = renew(subscription)
      assert taken() == [page]
      assert flag(invoice)

      assert {:ok, %Invoice{status: "paid"}} = completed(invoice, page, "paid")
      assert taken() == [page]
      assert Invoice.unbooked_payments(stored(invoice)) == []
    end

    test "with a delayed payment on its way is not charged again" do
      {subscription, invoice} = due!()
      page = open_page(invoice)
      pay_page(page)
      assert {:ok, :awaiting_payment} = completed(invoice, page, "unpaid")
      aged(invoice, 2)

      renew(subscription)
      assert taken() == [page]

      assert {:ok, %Invoice{status: "paid"}} = completed(invoice, page, "paid")
      assert Invoice.unbooked_payments(stored(invoice)) == []
    end

    test "is asked about again after an outage, not charged" do
      {subscription, invoice} = due!()
      subscription = past_due!(subscription)
      page = open_page(invoice)
      pay_page(page)

      provider(:up?, false)
      assert {:ok, :checkout_open} = dun(subscription)

      provider(:up?, true)
      aged(invoice, 1)
      dun(subscription)

      assert taken() == [page]
      assert flag(invoice)
    end

    test "that nobody paid is closed and the card charged, once" do
      {subscription, invoice} = due!()
      page = open_page(invoice)
      session!(page, "expired")
      aged(invoice, 2)

      assert {:ok, %Subscription{status: "active"}} = renew(subscription)
      assert taken() == ["card"]
      assert stored(invoice).metadata["checkout"]["closed_at"]
    end
  end

  # -- no answer ------------------------------------------------------------------

  describe "a provider that does not say what became of the session" do
    test "holds the charge back for three days after the expiry" do
      {subscription, invoice} = due!()
      open_page(invoice)
      provider(:up?, false)

      # Made three days ago: expired for two.
      aged(invoice, 3)

      assert {:ok, :checkout_open} = renew(subscription)
      assert taken() == []
      refute flag(invoice)
    end

    test "then leaves the invoice to an admin, uncharged" do
      {subscription, invoice} = due!()
      open_page(invoice)
      provider(:up?, false)
      aged(invoice, 5)

      renew(subscription)
      assert taken() == []
      assert flag(invoice)
    end

    test "and the late webhook still settles an invoice left to an admin" do
      {subscription, invoice} = due!()
      page = open_page(invoice)
      pay_page(page)
      provider(:up?, false)
      aged(invoice, 5)
      renew(subscription)

      assert {:ok, %Invoice{status: "paid"}} = completed(invoice, page, "paid")
      assert taken() == [page]
      refute flag(invoice)
      assert Invoice.unbooked_payments(stored(invoice)) == []
    end

    test "is not waited for again once the admin found no payment" do
      {subscription, invoice} = due!()
      open_page(invoice)
      provider(:up?, false)
      aged(invoice, 5)
      renew(subscription)
      assert flag(invoice)

      assert {:ok, _cleared} = Billing.confirm_no_payment_taken(stored(invoice))
      dun(subscription)

      assert taken() == ["card"]
      refute flag(invoice)
    end

    test "counts from the day the session was recorded when it has no expiry" do
      {subscription, invoice} = due!()
      open_page(invoice)
      provider(:up?, false)
      aged(invoice, 3, no_expiry: true)

      assert {:ok, :checkout_open} = renew(subscription)

      aged(invoice, 2, no_expiry: true)
      renew(subscription)

      assert taken() == []
      assert flag(invoice)
    end

    test "that knows no such session is not taken at its word within the three days" do
      {subscription, invoice} = due!()
      page = open_page(invoice)
      pay_page(page)
      # Other keys, another account: the session is still there for the customer.
      provider(:sessions, %{})

      renew(subscription)
      assert taken() == [page]
    end
  end

  # -- a session replaced by another ----------------------------------------------

  describe "a second page for the same invoice" do
    test "is refused when the first was paid, and the invoice waits for its webhook" do
      {subscription, invoice} = due!()
      subscription = past_due!(subscription)
      first = open_page(invoice)
      pay_page(first)

      assert {:error, :payment_under_review} = open_page(invoice)
      assert flag(invoice)
      refute "open" in Map.values(provider().sessions)

      dun(subscription)
      assert taken() == [first]

      assert {:ok, %Invoice{status: "paid"}} = completed(invoice, first, "paid")
      assert Invoice.unbooked_payments(stored(invoice)) == []
    end

    test "is refused when the first was paid and has expired since" do
      {_subscription, invoice} = due!()
      first = open_page(invoice)
      pay_page(first)
      aged(invoice, 2)

      assert {:error, :payment_under_review} = open_page(invoice)
      refute "open" in Map.values(provider().sessions)
    end

    test "leaves no first page to pay through after the charge" do
      {subscription, invoice} = due!()
      first = open_page(invoice)

      # Only closing fails: the provider still makes sessions.
      Req.Test.stub(__MODULE__, fn conn ->
        if conn.request_path =~ first,
          do: Req.Test.transport_error(conn, :timeout),
          else: answer(conn, provider())
      end)

      second = open_page(invoice)
      Req.Test.stub(__MODULE__, &answer(&1, provider()))

      renew(subscription)
      pay_page(first)
      if is_binary(second), do: pay_page(second)

      assert taken() == ["card"]
    end
  end
end
