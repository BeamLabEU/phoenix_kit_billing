defmodule PhoenixKitBilling.SubscriptionPeriodLengthTest do
  @moduledoc """
  A period is paid for by its invoice, so its length is the one that invoice was made
  for. The length used to be read from the plan at the time the money came in: a plan
  changed while the invoice was open let a month's price buy a year, and a year's
  price a month.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod, Subscription}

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

    :ok
  end

  describe "a plan changed while the period's invoice is open" do
    for {from, to, price} <- [{"month", "year", "500"}, {"year", "month", "5000"}],
        how <- [:dunning, :by_hand] do
      test "#{from} to #{to}, paid by #{how}, buys the #{from} that was billed" do
        {subscription, invoice} = declined!(plan(unquote(from)))
        {:ok, _} = Billing.change_subscription_type(subscription, plan(unquote(to)).uuid)

        pay(subscription, invoice, unquote(how))

        expected = if unquote(how) == :dunning, do: [unquote(price)], else: []
        assert charged() == expected
        assert_next_end(subscription, unquote(from), 1)
      end
    end

    test "one invoice moves the subscription once" do
      {subscription, invoice} = declined!(plan("month"))
      {:ok, _} = Billing.change_subscription_type(subscription, plan("year").uuid)

      pay(subscription, invoice, :dunning)
      moved = reload(subscription)
      dun(subscription)

      assert reload(subscription).current_period_end == moved.current_period_end
      assert charged() == ["500"]
    end

    test "the invoice records the length it was made for" do
      {_subscription, invoice} = declined!(plan("month", interval_count: 3))

      assert %{"interval" => "month", "interval_count" => 3} = invoice.metadata
    end
  end

  describe "a renewal with the plan unchanged" do
    for {interval, count} <- [{"day", 10}, {"week", 2}, {"month", 1}, {"month", 3}, {"year", 1}] do
      test "of #{count} #{interval} moves the period by it" do
        subscription = due!(plan(unquote(interval), interval_count: unquote(count)))
        approve()

        assert {:ok, _} = renew(subscription)

        renewed = reload(subscription)
        assert renewed.current_period_start == subscription.current_period_end
        assert_next_end(subscription, unquote(interval), unquote(count))
      end
    end
  end

  # Invoices made before the length was recorded, and ones whose record is damaged.
  describe "an open invoice that does not say its length" do
    test "advances by the plan, as before" do
      {subscription, invoice} = declined!(plan("month"))
      forget_length(invoice)

      log = capture_log(fn -> pay(subscription, invoice, :dunning) end)

      refute log =~ "billing length"
      assert_next_end(subscription, "month", 1)
    end

    for {what, damage} <- [
          {"an unknown interval", %{"interval" => "fortnight", "interval_count" => 1}},
          {"a zero count", %{"interval" => "year", "interval_count" => 0}},
          {"a count that is no number", %{"interval" => "year", "interval_count" => "1"}},
          {"an absurd count", %{"interval" => "year", "interval_count" => 1_000_000_000}},
          {"no count", %{"interval" => "year"}}
        ] do
      test "with #{what} advances by the plan after the charge, and says so" do
        {subscription, invoice} = declined!(plan("month"))
        forget_length(invoice)
        merge_metadata(invoice, unquote(Macro.escape(damage)))

        log = capture_log(fn -> pay(subscription, invoice, :dunning) end)

        assert log =~ "billing length"
        assert charged() == ["500"]
        assert Repo.get!(Invoice, invoice.uuid).status == "paid"
        assert_next_end(subscription, "month", 1)
      end
    end

    test "keeps a plan of another length from being taken" do
      {subscription, invoice} = declined!(plan("month"))
      forget_length(invoice)

      assert {:error, :period_invoice_open} =
               Billing.change_subscription_type(subscription, plan("year").uuid)

      assert {:error, :period_invoice_open} =
               Billing.change_subscription_type(
                 subscription,
                 plan("month", interval_count: 3).uuid
               )

      assert reload(subscription).subscription_type_uuid == subscription.subscription_type_uuid
    end

    test "lets a plan of the same length be taken" do
      {subscription, invoice} = declined!(plan("month"))
      forget_length(invoice)

      assert {:ok, _} = Billing.change_subscription_type(subscription, plan("month").uuid)
    end

    test "keeps one paid by hand from changing length until the period has moved" do
      {subscription, invoice} = declined!(plan("month"))
      forget_length(invoice)
      {:ok, _} = Billing.mark_invoice_paid(Repo.get!(Invoice, invoice.uuid))

      assert {:error, :period_invoice_open} =
               Billing.change_subscription_type(subscription, plan("year").uuid)

      dun(subscription)

      assert {:ok, _} = Billing.change_subscription_type(subscription, plan("year").uuid)
    end

    test "does not hold the change once voided" do
      {subscription, invoice} = declined!(plan("month"))
      forget_length(invoice)
      {:ok, _} = Billing.void_invoice(Repo.get!(Invoice, invoice.uuid), "test")

      assert {:ok, _} = Billing.change_subscription_type(subscription, plan("year").uuid)
    end
  end

  # -- helpers ------------------------------------------------------------------

  defp plan(interval, attrs \\ []) do
    price = if interval == "year", do: "50.00", else: "5.00"

    {:ok, type} =
      %{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new(price),
        currency: "EUR",
        interval: interval
      }
      |> Map.merge(Map.new(attrs))
      |> Billing.create_subscription_type()

    type
  end

  # Active, with its period about to end and nothing billed for it yet.
  defp due!(type) do
    user = fixture_user()

    {:ok, method} =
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
        payment_method_uuid: method.uuid,
        trial_days: 30
      })

    ends = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

    subscription
    |> Ecto.Changeset.change(%{status: "active", trial_end: nil, current_period_end: ends})
    |> Repo.update!()
  end

  # Past due, with the period's invoice open.
  defp declined!(type) do
    subscription = due!(type)

    stub(fn conn ->
      conn
      |> Plug.Conn.put_status(402)
      |> Req.Test.json(%{"error" => %{"code" => "card_declined", "message" => "Declined"}})
    end)

    {:ok, _} = renew(subscription)
    charged()
    Repo.delete_all(Oban.Job)
    subscription = reload(subscription)
    invoice = SubscriptionCharge.current_period_invoice(subscription)
    approve()

    {subscription, invoice}
  end

  defp pay(subscription, _invoice, :dunning), do: dun(subscription)

  defp pay(subscription, invoice, :by_hand) do
    {:ok, _} = Billing.mark_invoice_paid(Repo.get!(Invoice, invoice.uuid))
    dun(subscription)
  end

  defp approve do
    stub(fn conn ->
      id = System.unique_integer([:positive])

      Req.Test.json(conn, %{
        "id" => "pi_#{id}",
        "status" => "succeeded",
        "latest_charge" => "ch_#{id}"
      })
    end)
  end

  defp stub(answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:charge, URI.decode_query(body)["amount"]})
      answer.(conn)
    end)
  end

  defp charged(acc \\ []) do
    receive do
      {:charge, amount} -> charged([amount | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp renew(subscription) do
    SubscriptionRenewalWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp dun(subscription) do
    SubscriptionDunningWorker.perform(%Oban.Job{
      args: %{"subscription_uuid" => subscription.uuid}
    })
  end

  defp reload(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp assert_next_end(subscription, interval, count) do
    from = DateTime.to_date(subscription.current_period_end)

    expected =
      case interval do
        "day" -> Date.add(from, count)
        "week" -> Date.add(from, 7 * count)
        "month" -> Date.shift(from, month: count)
        "year" -> Date.shift(from, year: count)
      end

    stored = reload(subscription)
    assert stored.status == "active"
    assert DateTime.to_date(stored.current_period_end) == expected
  end

  defp forget_length(invoice) do
    stored = Repo.get!(Invoice, invoice.uuid)

    stored
    |> Ecto.Changeset.change(metadata: Map.drop(stored.metadata, ~w(interval interval_count)))
    |> Repo.update!()
  end

  defp merge_metadata(invoice, extra) do
    stored = Repo.get!(Invoice, invoice.uuid)

    stored
    |> Ecto.Changeset.change(metadata: Map.merge(stored.metadata, extra))
    |> Repo.update!()
  end
end
