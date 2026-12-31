defmodule PhoenixKitBilling.RefundPendingTest do
  @moduledoc """
  A refund whose outcome is not known. The invoice is marked before the provider is
  asked, so a lost answer or a dead process leaves a trace: no other refund goes out
  until it is settled, and the same one is sent again under the same key.
  """

  use PhoenixKitBilling.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice, Providers, Transaction}
  alias PhoenixKitBilling.Providers.{EveryPay, PayPal}
  alias PhoenixKitBilling.WebhookProcessor

  import Ecto.Query

  @keys [
    billing_stripe: ~w(secret_key),
    billing_everypay: ~w(test api_username api_secret account_name),
    billing_paypal: ~w(client_id client_secret)
  ]

  setup do
    Repo.delete_all(Currency)

    {:ok, _eur} =
      Billing.create_currency(%{
        code: "EUR",
        name: "Euro",
        symbol: "€",
        is_default: true,
        exchange_rate: "1.0"
      })

    Settings.update_setting("billing_enabled", "true")

    for {provider, fields} <- @keys do
      Settings.update_setting("#{provider}_enabled", "true")
      for field <- fields, do: Settings.update_setting("#{provider}_#{field}", "x")
    end

    Settings.update_setting("billing_everypay_test", "true")

    for key <- [:stripe_req_options, :everypay_req_options, :paypal_req_options] do
      Application.put_env(:phoenix_kit_billing, key, plug: {Req.Test, __MODULE__})
    end

    on_exit(fn ->
      for key <- [:stripe_req_options, :everypay_req_options, :paypal_req_options] do
        Application.delete_env(:phoenix_kit_billing, key)
      end

      for {provider, fields} <- @keys do
        Settings.update_setting("#{provider}_enabled", "false")
        for field <- fields, do: Settings.update_setting("#{provider}_#{field}", "")
      end
    end)

    :ok
  end

  # -- helpers ------------------------------------------------------------------

  defp paid_invoice(payments \\ [{"30.00", "stripe", "pi_123"}]) do
    total = Enum.reduce(payments, Decimal.new(0), &Decimal.add(&2, elem(&1, 0)))

    {:ok, invoice} =
      Billing.create_invoice(fixture_user(), %{total: total, currency: "EUR"})

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)

    Enum.reduce(payments, invoice, fn {amount, method, id}, invoice ->
      {:ok, _} =
        Billing.record_payment(
          invoice,
          %{amount: amount, payment_method: method, provider_transaction_id: id},
          nil
        )

      stored(invoice)
    end)
  end

  defp stored(invoice), do: Repo.get!(Invoice, invoice.uuid)
  defp pending(invoice), do: Invoice.refund_pending(stored(invoice))

  defp refunds(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid and t.amount < 0))
  end

  # `answer` gets the conn of each refund request; every one is sent to the test.
  defp stripe(answer) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      send(test_pid, {:stripe, conn.method, conn.request_path, params, key})
      answer.(conn)
    end)
  end

  defp made(status \\ "succeeded") do
    fn conn ->
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()

      Req.Test.json(conn, %{
        "id" => "re_" <> Integer.to_string(:erlang.phash2(key)),
        "object" => "refund",
        "amount" => 1000,
        "currency" => "eur",
        "status" => status,
        "payment_intent" => "pi_123"
      })
    end
  end

  defp lost, do: &Req.Test.transport_error(&1, :timeout)

  defp error(status, type) do
    fn conn ->
      conn
      |> Plug.Conn.put_status(status)
      |> Req.Test.json(%{"error" => %{"type" => type, "message" => "No"}})
    end
  end

  defp refund(invoice, attrs), do: Billing.refund_at_provider(invoice, attrs)

  # A refund of 10.00 whose answer was lost.
  defp unresolved(invoice \\ nil) do
    invoice = invoice || paid_invoice()
    stripe(lost())

    capture_log(fn ->
      assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "10.00"})
    end)

    assert_received {:stripe, "POST", _, _, key}
    {invoice, key}
  end

  defp age(invoice, seconds) do
    invoice = stored(invoice)
    at = DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()

    metadata =
      Map.update!(invoice.metadata, "refund_pending", fn pending ->
        Map.merge(pending, %{"first_sent_at" => at, "last_sent_at" => at})
      end)

    invoice
    |> Ecto.Changeset.change(metadata: metadata)
    |> Repo.update!()
  end

  # -- the mark -------------------------------------------------------------------

  describe "the mark" do
    test "is committed before the provider is asked, and gone once the refund is booked" do
      invoice = paid_invoice()
      test_pid = self()

      stripe(fn conn ->
        send(test_pid, {:at_request, pending(invoice), Repo.in_transaction?()})
        made().(conn)
      end)

      assert {:ok, [_]} = refund(invoice, %{amount: "10.00"})

      assert_received {:at_request, %{"amount" => "10.00", "key" => key}, false}
      assert_received {:stripe, "POST", _, _, ^key}
      assert pending(invoice) == nil
    end

    test "stays when the process dies while the provider is asked" do
      invoice = paid_invoice()
      stripe(fn _conn -> raise "the process died here" end)

      capture_log(fn ->
        assert_raise RuntimeError, fn -> refund(invoice, %{amount: "10.00"}) end
      end)

      assert %{"state" => "sending", "amount" => "10.00", "provider" => "stripe"} =
               pending(invoice)

      assert refunds(invoice) == []
    end

    test "stays when the answer is lost or says nothing certain" do
      for answer <- [lost(), error(500, "api_error"), error(409, "idempotency_error")] do
        invoice = paid_invoice()
        stripe(answer)

        capture_log(fn ->
          assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "10.00"})
        end)

        assert %{"state" => "unknown"} = pending(invoice)
      end
    end

    test "goes when the provider refused or reports the refund failed" do
      invoice = paid_invoice()

      stripe(error(400, "invalid_request_error"))
      capture_log(fn -> assert {:error, _} = refund(invoice, %{amount: "10.00"}) end)
      assert pending(invoice) == nil

      stripe(made("failed"))
      assert {:error, :request_failed} = refund(invoice, %{amount: "10.00"})
      assert pending(invoice) == nil
    end

    test "is not written inside a caller's transaction, and nothing is sent" do
      invoice = paid_invoice()
      stripe(made())

      assert {:ok, {:error, :in_transaction}} =
               Repo.transaction(fn -> refund(invoice, %{amount: "10.00"}) end)

      refute_received {:stripe, _, _, _, _}
      assert pending(invoice) == nil
    end

    test "cannot be written or wiped through a changeset" do
      {invoice, _key} = unresolved()

      changed =
        invoice
        |> stored()
        |> Invoice.changeset(%{metadata: %{"note" => "x", "refund_pending" => nil}})
        |> Repo.update!()

      assert %{"amount" => "10.00"} = Invoice.refund_pending(changed)
    end
  end

  # -- while it is there ----------------------------------------------------------

  describe "while a refund is unresolved" do
    test "another amount is refused with nothing sent" do
      {invoice, _key} = unresolved()
      stripe(made())

      assert {:error, :refund_unresolved} = refund(invoice, %{amount: "5.00"})
      assert {:error, :refund_unresolved} = refund(invoice, %{})
      refute_received {:stripe, _, _, _, _}
    end

    test "the same amount goes again under the same key and is booked once" do
      {invoice, key} = unresolved()
      stripe(made())

      # A caller's key that is not the one stored names another request.
      assert {:error, :refund_unresolved} =
               refund(invoice, %{amount: "10.00", idempotency_key: "another"})

      refute_received {:stripe, _, _, _, _}
      assert {:ok, [_]} = refund(invoice, %{amount: "10.00"})

      assert_received {:stripe, "POST", _, _, ^key}
      assert [%{amount: amount}] = refunds(invoice)
      assert Decimal.equal?(amount, Decimal.new("-10.00"))
      assert pending(invoice) == nil
    end

    test "a refusal of the retry does not clear it: the first may have gone through" do
      {invoice, _key} = unresolved()
      stripe(error(400, "invalid_request_error"))

      capture_log(fn -> assert {:error, _} = refund(invoice, %{amount: "10.00"}) end)

      assert %{"amount" => "10.00"} = pending(invoice)
    end

    test "the retry is the payment and amount that were sent, not a new split" do
      invoice = paid_invoice([{"20.00", "stripe", "pi_old"}, {"10.00", "stripe", "pi_123"}])
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # The newest payment (10.00) is refunded, the answer for the next leg is lost.
      stripe(fn conn ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0,
          do: made().(conn),
          else: lost().(conn)
      end)

      capture_log(fn ->
        assert {:error, {:partially_refunded, [_], {:outcome_unknown, _}}} =
                 refund(invoice, %{amount: "15.00"})
      end)

      assert_received {:stripe, "POST", _, _, _}
      assert_received {:stripe, "POST", _, %{"amount" => "500"}, key}

      stripe(fn conn ->
        Req.Test.json(conn, %{
          "id" => "re_leg",
          "amount" => 500,
          "currency" => "eur",
          "status" => "succeeded",
          "payment_intent" => "pi_old"
        })
      end)

      assert {:ok, [_]} = refund(invoice, %{amount: "5.00"})
      assert_received {:stripe, "POST", _, %{"payment_intent" => "pi_old"}, ^key}
    end

    test "Stripe's running total is read before a key it no longer keeps is sent again" do
      {invoice, key} = unresolved()
      age(invoice, 24 * 3600)

      charge = fn refunded ->
        fn conn ->
          case conn.method do
            "GET" ->
              Req.Test.json(conn, %{
                "id" => "pi_123",
                "object" => "payment_intent",
                "currency" => "eur",
                "latest_charge" => %{
                  "object" => "charge",
                  "amount_refunded" => refunded,
                  "currency" => "eur"
                }
              })

            "POST" ->
              made().(conn)
          end
        end
      end

      stripe(charge.(1000))

      capture_log(fn ->
        assert {:error, :refund_unresolved} = refund(invoice, %{amount: "10"})
      end)

      assert_received {:stripe, "GET", _, _, _}
      refute_received {:stripe, "POST", _, _, _}

      stripe(charge.(0))
      assert {:ok, [_]} = refund(invoice, %{amount: "10.00"})
      assert_received {:stripe, "POST", _, _, ^key}
    end

    test "PayPal is not asked again past the time it keeps a key" do
      invoice = paid_invoice([{"30.00", "paypal", "cap_1"}])
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/v1/oauth2/token" ->
            Req.Test.json(conn, %{"access_token" => "t"})

          _refund ->
            send(test_pid, :paypal)
            Req.Test.transport_error(conn, :timeout)
        end
      end)

      capture_log(fn ->
        assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "10.00"})
        assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "10.00"})
      end)

      assert_received :paypal
      assert_received :paypal

      age(invoice, 45 * 24 * 3600)
      assert {:error, :refund_unresolved} = refund(invoice, %{amount: "10.00"})
      refute_received :paypal
    end

    test "EveryPay, which takes no key, is not asked again" do
      invoice = paid_invoice([{"30.00", "everypay", "ref_1"}])
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, :everypay)
        Req.Test.transport_error(conn, :timeout)
      end)

      capture_log(fn ->
        assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "10.00"})
      end)

      assert_received :everypay
      assert {:error, :refund_unresolved} = refund(invoice, %{amount: "10.00"})
      refute_received :everypay
    end
  end

  # -- settling it ----------------------------------------------------------------

  describe "settling" do
    test "the provider's refund webhook books it and clears the mark" do
      {invoice, _key} = unresolved()

      {:ok, event} =
        Providers.handle_webhook_event(:stripe, %{
          "id" => "evt_1",
          "type" => "charge.refunded",
          "data" => %{
            "object" => %{
              "id" => "ch_1",
              "object" => "charge",
              "amount" => 3000,
              "amount_refunded" => 1000,
              "currency" => "eur",
              "payment_intent" => "pi_123"
            }
          }
        })

      capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end)

      assert [_] = refunds(invoice)
      assert pending(invoice) == nil
    end

    test "a refund of the amount recorded by hand is not blocked, and clears the mark" do
      {invoice, _key} = unresolved()

      assert {:ok, _} =
               Billing.record_refund(
                 stored(invoice),
                 %{
                   amount: "4.00",
                   payment_method: "stripe",
                   description: "another, made in the dashboard"
                 },
                 nil
               )

      assert %{"amount" => "10.00"} = pending(invoice)

      assert {:ok, _} =
               Billing.record_refund(
                 stored(invoice),
                 %{
                   amount: "6.00",
                   payment_method: "stripe",
                   description: "made in the dashboard"
                 },
                 nil
               )

      assert pending(invoice) == nil
    end

    test "a refund recorded as returned another way leaves the mark" do
      {invoice, _key} = unresolved()

      assert {:ok, _} =
               Billing.record_refund(
                 stored(invoice),
                 %{
                   amount: "10.00",
                   payment_method: "bank",
                   description: "cash"
                 },
                 nil
               )

      assert %{"amount" => "10.00"} = pending(invoice)
    end

    test "an admin who checked at the provider clears the mark they saw" do
      {invoice, key} = unresolved()

      # Not while the request may still be running.
      assert {:error, :refund_unresolved} = Billing.confirm_no_refund_made(invoice, key)
      age(invoice, 600)

      assert {:error, :refund_unresolved} = Billing.confirm_no_refund_made(invoice, "older")

      assert {:ok, cleared, %{"key" => ^key}} = Billing.confirm_no_refund_made(invoice, key)
      assert Invoice.refund_pending(cleared) == nil
      assert {:ok, _, nil} = Billing.confirm_no_refund_made(invoice, key)

      stripe(made())
      assert {:ok, [_]} = refund(invoice, %{amount: "5.00"})
    end

    test "a request that may still be running cannot be called not made" do
      invoice = paid_invoice()
      stripe(fn _conn -> raise "the process died here" end)

      capture_log(fn ->
        assert_raise RuntimeError, fn -> refund(invoice, %{amount: "10.00"}) end
      end)

      %{"key" => key} = pending(invoice)
      assert {:error, :refund_unresolved} = Billing.confirm_no_refund_made(invoice, key)

      age(invoice, 3600)
      stripe(lost())

      capture_log(fn ->
        assert {:ok, _, %{"key" => ^key}} = Billing.confirm_no_refund_made(invoice, key)
      end)
    end
  end

  # -- made at the provider and not booked ----------------------------------------

  describe "a refund the ledger would not take" do
    # The invoice's paid amount is gone while the provider is asked.
    defp not_recorded do
      invoice = paid_invoice()

      stripe(fn conn ->
        Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
          set: [paid_amount: Decimal.new("0")]
        )

        made().(conn)
      end)

      capture_log(fn ->
        assert {:error, {:refunded_not_recorded, _, _}} = refund(invoice, %{amount: "10.00"})
      end)

      assert_received {:stripe, "POST", _, _, key}
      assert %{"state" => "not_recorded"} = pending(invoice)
      {invoice, key}
    end

    test "cannot be called not made" do
      {invoice, key} = not_recorded()

      assert {:error, :refund_unresolved} = Billing.confirm_no_refund_made(invoice, key)
      assert %{"state" => "not_recorded"} = pending(invoice)
    end

    test "is booked by sending it again once the ledger takes it" do
      {invoice, key} = not_recorded()
      stripe(made())

      # No more goes out than the invoice still holds as paid.
      assert {:error, :exceeds_paid_amount} = refund(invoice, %{amount: "10.00"})
      refute_received {:stripe, _, _, _, _}

      Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
        set: [paid_amount: Decimal.new("30.00")]
      )

      assert {:ok, [_]} = refund(invoice, %{amount: "10.00"})
      assert_received {:stripe, "POST", _, _, ^key}
      assert [_one] = refunds(invoice)
      assert pending(invoice) == nil
    end

    test "can be set aside by an admin who dealt with it, and only such a one" do
      {invoice, key} = not_recorded()

      assert {:ok, _, %{"key" => ^key}} = Billing.dismiss_unrecorded_refund(invoice, key)
      assert pending(invoice) == nil

      {other, other_key} = unresolved()

      assert {:error, :refund_unresolved} =
               Billing.dismiss_unrecorded_refund(other, other_key)
    end
  end

  # -- what each provider calls unknown -------------------------------------------

  describe "what a provider's answer says" do
    test "PayPal: a refusal by status, anything else unknown" do
      answer = fn status, body ->
        Req.Test.stub(__MODULE__, fn conn ->
          case conn.request_path do
            "/v1/oauth2/token" ->
              Req.Test.json(conn, %{"access_token" => "t"})

            _refund when status == :lost ->
              Req.Test.transport_error(conn, :timeout)

            _refund ->
              conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
          end
        end)

        capture_log(fn ->
          send(self(), PayPal.create_refund("cap_1", nil, currency: "EUR"))
        end)

        receive do
          result -> result
        end
      end

      for status <- [400, 401, 403, 404, 422, 429] do
        assert {:error, "API error"} = answer.(status, %{})
      end

      for status <- [409, 500, 503] do
        assert {:error, {:outcome_unknown, _}} = answer.(status, %{})
      end

      assert {:error, {:outcome_unknown, _}} = answer.(:lost, %{})
      assert {:error, {:outcome_unknown, _}} = answer.(200, %{"status" => "COMPLETED"})
    end

    test "EveryPay: a refusal by status, anything else unknown" do
      answer = fn status, body ->
        Req.Test.stub(__MODULE__, fn conn ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
        end)

        capture_log(fn ->
          send(self(), EveryPay.create_refund("ref_1", Decimal.new("1.00"), []))
        end)

        receive do
          result -> result
        end
      end

      for status <- [400, 401, 403, 404, 422, 429] do
        assert {:error, %{"status" => ^status}} = answer.(status, %{})
      end

      assert {:error, {:outcome_unknown, _}} = answer.(500, %{})

      assert {:error, {:outcome_unknown, _}} =
               answer.(200, %{"payment_state" => "sent_for_processing"})

      assert {:error, {:outcome_unknown, _}} = answer.(200, %{"unexpected" => true})
    end
  end
end
