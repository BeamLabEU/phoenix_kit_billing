defmodule PhoenixKitBilling.Providers.RazorpayRefundKeyTest do
  @moduledoc """
  Razorpay refunds and a lost answer. The caller's idempotency key goes to Razorpay
  as `X-Refund-Idempotency` and as the refund's `receipt`, so a retry cannot make a
  second refund. A 400 is then ambiguous - the retry of a refund already made is
  answered with one - so the payment's refunds are read back before anything is
  called a refusal.
  """

  use PhoenixKitBilling.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice, Transaction}
  alias PhoenixKitBilling.Providers.Razorpay
  alias PhoenixKitBilling.Providers.Types.RefundResult

  import Ecto.Query

  @key "pkb-refund:payment:0:10.00"
  @hash :sha256 |> :crypto.hash(@key) |> Base.encode16(case: :lower)
  @receipt binary_part(@hash, 0, 40)
  @used "The value passed in the receipt parameter has already been used for an earlier refund on the same payment. receipt is treated as an idempotency key."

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
    Settings.update_setting("billing_razorpay_enabled", "true")
    Settings.update_setting("billing_razorpay_key_id", "rzp_test_1")
    Settings.update_setting("billing_razorpay_key_secret", "secret")
    Application.put_env(:phoenix_kit_billing, :razorpay_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :razorpay_req_options)
      Settings.update_setting("billing_razorpay_enabled", "false")
      Settings.update_setting("billing_razorpay_key_id", "")
      Settings.update_setting("billing_razorpay_key_secret", "")
    end)

    :ok
  end

  # `post` answers the refund request, `list` the read-back of the payment's refunds,
  # given the `skip` asked for. Every request is sent to the test.
  defp razorpay(post, list \\ fn conn, _skip -> Req.Test.json(conn, collection([])) end) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case conn.method do
        "POST" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          header = conn |> Plug.Conn.get_req_header("x-refund-idempotency") |> List.first()
          send(test_pid, {:posted, conn.request_path, Jason.decode!(body), header})
          post.(conn)

        "GET" ->
          send(test_pid, {:listed, conn.request_path, conn.query_params})
          list.(conn, String.to_integer(conn.query_params["skip"] || "0"))
      end
    end)
  end

  defp answer(status, body) do
    fn conn -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body) end
  end

  defp refused(description),
    do: answer(400, %{"error" => %{"code" => "BAD_REQUEST_ERROR", "description" => description}})

  defp listing(items), do: fn conn, _skip -> Req.Test.json(conn, collection(items)) end

  defp collection(items),
    do: %{"entity" => "collection", "count" => length(items), "items" => items}

  defp rfnd(id, receipt, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "entity" => "refund",
        "amount" => 1000,
        "currency" => "EUR",
        "payment_id" => "pay_1",
        "receipt" => receipt,
        "status" => "processed"
      },
      extra
    )
  end

  defp create(opts \\ [idempotency_key: @key]) do
    Razorpay.create_refund("pay_1", Decimal.new("10.00"), [currency: "EUR"] ++ opts)
  end

  describe "the key sent with a refund" do
    test "is the header and the receipt, the same for a retry" do
      razorpay(answer(200, rfnd("rfnd_1", @receipt)))

      assert {:ok, %RefundResult{id: "rfnd_1"}} = create()
      assert {:ok, %RefundResult{id: "rfnd_1"}} = create()

      assert_received {:posted, "/v1/payments/pay_1/refund", body, @hash}
      assert body == %{"amount" => 1000, "notes" => %{}, "receipt" => @receipt}
      assert_received {:posted, _, ^body, @hash}
      refute_received {:listed, _, _}
    end

    test "differs for another key" do
      razorpay(answer(200, rfnd("rfnd_2", "other")))

      assert {:ok, _} = create(idempotency_key: @key <> ":f1")

      assert_received {:posted, _, %{"receipt" => receipt}, header}
      refute receipt == @receipt
      refute header == @hash
    end

    test "is left out when the caller gave none" do
      razorpay(answer(200, rfnd("rfnd_3", nil)))

      assert {:ok, _} = create([])

      assert_received {:posted, _, body, nil}
      refute Map.has_key?(body, "receipt")
    end
  end

  describe "a 400 for a refund" do
    test "is the refund already made, when the payment's refunds hold our receipt" do
      others = for n <- 1..100, do: rfnd("rfnd_o#{n}", "other#{n}")

      razorpay(refused(@used), fn
        conn, 0 -> Req.Test.json(conn, collection(others))
        conn, 100 -> Req.Test.json(conn, collection([rfnd("rfnd_1", @receipt)]))
      end)

      capture_log(fn -> assert {:ok, %RefundResult{id: "rfnd_1"}} = create() end)

      assert_received {:listed, "/v1/payments/pay_1/refunds", %{"count" => "100", "skip" => "0"}}
      assert_received {:listed, _, %{"skip" => "100"}}
    end

    test "is a refusal when other refunds are there and ours is not" do
      razorpay(
        refused("The refund amount provided is greater than amount captured"),
        listing([rfnd("rfnd_o", "other")])
      )

      capture_log(fn ->
        assert {:error, "The refund amount provided is greater than amount captured"} = create()
      end)
    end

    test "is a refusal when the payment has no refunds at all" do
      razorpay(refused("Your account does not have enough balance"))

      capture_log(fn ->
        assert {:error, "Your account does not have enough balance"} = create()
      end)
    end

    test "leaves the outcome unknown when the list cannot be read" do
      razorpay(refused("Something is wrong"), fn conn, _skip ->
        Plug.Conn.send_resp(conn, 500, "down")
      end)

      capture_log(fn -> assert {:error, {:outcome_unknown, "Something is wrong"}} = create() end)
    end

    test "leaves the outcome unknown when the answer holds no list" do
      razorpay(refused("Something is wrong"), fn conn, _skip ->
        Req.Test.json(conn, %{"entity" => "collection"})
      end)

      capture_log(fn -> assert {:error, {:outcome_unknown, "Something is wrong"}} = create() end)
    end

    test "leaves the outcome unknown when the list is read only in part" do
      others = for n <- 1..100, do: rfnd("rfnd_o#{n}", "other#{n}")

      razorpay(refused("Something is wrong"), fn
        conn, 0 -> Req.Test.json(conn, collection(others))
        conn, 100 -> Plug.Conn.send_resp(conn, 500, "down")
      end)

      capture_log(fn -> assert {:error, {:outcome_unknown, "Something is wrong"}} = create() end)
    end

    test "leaves the outcome unknown when the receipt is taken but not listed" do
      razorpay(refused(@used), listing([rfnd("rfnd_o", "other")]))

      capture_log(fn -> assert {:error, {:outcome_unknown, @used}} = create() end)

      razorpay(refused(@used))

      capture_log(fn -> assert {:error, {:outcome_unknown, @used}} = create() end)
    end
  end

  describe "other answers to a refund" do
    test "no answer, a server error and a key still in use leave the outcome unknown" do
      for post <- [
            &Req.Test.transport_error(&1, :timeout),
            answer(500, %{"error" => %{"description" => "Internal"}}),
            answer(409, %{"error" => %{"description" => "In progress"}}),
            answer(200, "not a refund")
          ] do
        razorpay(post)

        capture_log(fn -> assert {:error, {:outcome_unknown, _}} = create() end)
      end

      refute_received {:listed, _, _}
    end

    test "a rejected key or an unknown payment is a refusal" do
      for status <- [401, 403, 404, 429] do
        razorpay(answer(status, %{"error" => %{"description" => "No"}}))

        capture_log(fn -> assert {:error, "No"} = create() end)
      end
    end
  end

  # A razorpay payment of 30.00 on an invoice, to refund through billing.
  defp paid_invoice do
    {:ok, invoice} =
      Billing.create_invoice(fixture_user(), %{total: Decimal.new("30.00"), currency: "EUR"})

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)

    {:ok, _} =
      Billing.record_payment(
        invoice,
        %{amount: "30.00", payment_method: "razorpay", provider_transaction_id: "pay_1"},
        nil
      )

    Billing.get_invoice(invoice.uuid)
  end

  describe "a refund through billing that Razorpay refused" do
    # The same amount again, as after a topped-up balance: while a mark is held the
    # key already sent goes out, so a new one shows that none is.
    test "holds nothing: the same amount goes out under the next request's key" do
      invoice = paid_invoice()
      razorpay(refused("Your account does not have enough balance"))

      capture_log(fn ->
        assert {:error, "Your account does not have enough balance"} =
                 Billing.refund_at_provider(invoice, %{amount: "10.00", idempotency_key: "one"})
      end)

      assert_received {:posted, _, _, first}
      assert Invoice.refund_pending(Billing.get_invoice(invoice.uuid)) == nil

      razorpay(answer(200, rfnd("rfnd_1", "r")))

      assert {:ok, [_]} =
               Billing.refund_at_provider(invoice, %{amount: "10.00", idempotency_key: "two"})

      assert_received {:posted, _, _, second}
      refute second == first
    end
  end

  describe "a refund through billing whose answer was lost" do
    test "is booked once by the retry" do
      invoice = paid_invoice()
      test_pid = self()

      razorpay(&Req.Test.transport_error(&1, :timeout))

      capture_log(fn ->
        assert {:error, {:outcome_unknown, _}} =
                 Billing.refund_at_provider(invoice, %{amount: "10.00"})
      end)

      assert_received {:posted, _, %{"receipt" => receipt}, _header}

      razorpay(refused(@used), fn conn, _skip ->
        send(test_pid, :read_back)
        Req.Test.json(conn, collection([rfnd("rfnd_1", receipt)]))
      end)

      capture_log(fn ->
        assert {:ok, [_]} = Billing.refund_at_provider(invoice, %{amount: "10.00"})
      end)

      assert_received {:posted, _, %{"receipt" => ^receipt}, _header}
      assert_received :read_back

      assert [refund] =
               Repo.all(
                 from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid and t.amount < 0)
               )

      assert refund.provider_transaction_id == "rfnd_1"
      assert Decimal.equal?(refund.amount, Decimal.new("-10.00"))
    end
  end
end
