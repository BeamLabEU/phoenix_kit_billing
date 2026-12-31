defmodule PhoenixKitBilling.RefundRepeatRulesTest do
  @moduledoc """
  When a refund is sent again, and when it is not: the ledger rows say what has
  been refunded, the mark of an unresolved refund what was sent. The provider of
  these tests keeps idempotency keys and counts the money it gave back.
  """

  use PhoenixKitBilling.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Errors, Invoice, Providers, Transaction}
  alias PhoenixKitBilling.WebhookProcessor

  @keys [
    billing_stripe: ~w(secret_key),
    billing_everypay: ~w(test api_username api_secret account_name),
    billing_paypal: ~w(client_id client_secret),
    billing_razorpay: ~w(key_id key_secret)
  ]
  @opts [:stripe_req_options, :everypay_req_options, :paypal_req_options, :razorpay_req_options]
  @day 86_400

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

    for key <- @opts do
      Application.put_env(:phoenix_kit_billing, key, plug: {Req.Test, __MODULE__})
    end

    on_exit(fn ->
      for key <- @opts, do: Application.delete_env(:phoenix_kit_billing, key)

      for {provider, fields} <- @keys do
        Settings.update_setting("#{provider}_enabled", "false")
        for field <- fields, do: Settings.update_setting("#{provider}_#{field}", "")
      end
    end)

    {:ok, bank} = Agent.start_link(fn -> %{made: [], seq: 0, next: [], total: :known} end)
    Process.put(:bank, bank)
    :ok
  end

  # -- the pretend provider -------------------------------------------------------

  # What the next refund requests meet, in order; `:ok` once the list is used up.
  # `:lost` - made, the answer never arrives. `:unsent` - never made. A function
  # gets the conn and answers itself.
  defp answers(list), do: Agent.update(bank(), &%{&1 | next: list})

  defp bank, do: Process.get(:bank)
  defp made, do: Agent.get(bank(), fn s -> Enum.map(s.made, & &1.amount) end)

  # A refund made at the provider that billing did not ask for.
  defp dashboard(amount) do
    Agent.update(bank(), fn s ->
      r = %{id: "re_dash#{s.seq + 1}", key: nil, amount: amount, pay: nil}
      %{s | made: s.made ++ [r], seq: s.seq + 1}
    end)
  end

  # The last refund the provider took did not go through there after all.
  defp fails_at_provider do
    Agent.update(bank(), fn s ->
      %{s | made: List.update_at(s.made, -1, &Map.put(&1, :status, "failed"))}
    end)
  end

  defp total_unreadable, do: Agent.update(bank(), &%{&1 | total: :unreadable})

  defp provider(method) do
    test = self()
    bank = bank()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      conn = Plug.Conn.fetch_query_params(conn)

      cond do
        conn.request_path == "/v1/oauth2/token" ->
          Req.Test.json(conn, %{"access_token" => "t"})

        conn.method == "GET" ->
          read(conn, bank, method)

        String.ends_with?(conn.request_path, "/cancel") or
            String.ends_with?(conn.request_path, "/expire") ->
          Req.Test.json(conn, %{"status" => "expired"})

        true ->
          send(test, {:post, method, body})
          post(conn, bank, method, body)
      end
    end)
  end

  defp header(conn, name), do: conn |> Plug.Conn.get_req_header(name) |> List.first()

  defp minor(value),
    do: value |> to_string() |> Decimal.new() |> Decimal.mult(100) |> Decimal.to_integer()

  defp asked(conn, "stripe", body) do
    params = URI.decode_query(body)

    {header(conn, "idempotency-key"), String.to_integer(params["amount"]),
     params["payment_intent"] || params["charge"]}
  end

  defp asked(conn, "paypal", body) do
    amount = body |> Jason.decode!() |> get_in(["amount", "value"]) |> minor()
    [_, pay, "refund"] = conn.request_path |> String.split("/") |> Enum.take(-3)
    {header(conn, "paypal-request-id"), amount, pay}
  end

  defp asked(conn, "razorpay", body) do
    params = Jason.decode!(body)
    pay = conn.request_path |> String.split("/") |> Enum.at(-2)
    {params["receipt"], params["amount"], pay}
  end

  defp asked(_conn, "everypay", body) do
    params = Jason.decode!(body)
    {nil, minor(params["amount"]), params["payment_reference"]}
  end

  defp post(conn, bank, method, body) do
    {key, amount, pay} = asked(conn, method, body)

    step =
      Agent.get_and_update(bank, fn
        %{next: [step | rest]} = s -> {step, %{s | next: rest}}
        s -> {:ok, s}
      end)

    case step do
      fun when is_function(fun, 1) -> fun.(conn)
      :unsent -> Req.Test.transport_error(conn, :timeout)
      step -> answer_request(conn, bank, method, {key, amount, pay}, step)
    end
  end

  # The provider makes the refund (or finds the one made under this key) and
  # answers, loses the answer, or refuses a receipt it has seen.
  defp answer_request(conn, bank, method, {key, amount, pay}, step) do
    {old, new} =
      Agent.get_and_update(bank, fn s ->
        case key && Enum.find(s.made, &(&1.key == key)) do
          nil ->
            r = %{id: "re_#{s.seq + 1}_#{pay}", key: key, amount: amount, pay: pay}
            {{nil, r}, %{s | made: s.made ++ [r], seq: s.seq + 1}}

          old ->
            {{old, nil}, s}
        end
      end)

    cond do
      step == :lost ->
        Req.Test.transport_error(conn, :timeout)

      method == "razorpay" and old != nil ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{
          "error" => %{
            "code" => "BAD_REQUEST_ERROR",
            "description" => "Duplicate receipt found for this refund request."
          }
        })

      true ->
        r = old || new

        conn =
          if old && method == "stripe",
            do: Plug.Conn.put_resp_header(conn, "idempotent-replayed", "true"),
            else: conn

        Req.Test.json(conn, answer(method, r, pay, total(bank)))
    end
  end

  defp total(bank), do: Agent.get(bank, &Enum.sum(Enum.map(&1.made, fn r -> r.amount end)))

  defp answer("stripe", r, pay, _total) do
    %{
      "id" => r.id,
      "object" => "refund",
      "amount" => r.amount,
      "currency" => "eur",
      "status" => "succeeded",
      "payment_intent" => pay
    }
  end

  defp answer("paypal", r, _pay, _total), do: %{"id" => r.id, "status" => "COMPLETED"}
  defp answer("razorpay", r, pay, _total), do: razorpay_refund(r, pay)

  defp answer("everypay", _r, pay, total) do
    %{
      "payment_reference" => pay,
      "payment_state" => "refunded",
      "refunds" => [%{"amount" => total / 100}]
    }
  end

  defp razorpay_refund(r, pay) do
    %{
      "id" => r.id,
      "entity" => "refund",
      "amount" => r.amount,
      "currency" => "EUR",
      "payment_id" => pay,
      "receipt" => r.key,
      "status" => Map.get(r, :status, "processed")
    }
  end

  defp read(conn, bank, method) do
    %{made: made, total: readable} = Agent.get(bank, & &1)
    pay = conn.request_path |> String.split("/") |> Enum.at(-1)

    case {method, readable} do
      {_, :unreadable} ->
        Req.Test.transport_error(conn, :timeout)

      {"stripe", _} ->
        Req.Test.json(conn, %{
          "id" => pay,
          "object" => "payment_intent",
          "currency" => "eur",
          "latest_charge" => %{
            "object" => "charge",
            "amount_refunded" => total(bank),
            "currency" => "eur"
          }
        })

      {"everypay", _} ->
        Req.Test.json(conn, %{
          "payment_reference" => pay,
          "payment_state" => "refunded",
          "currency" => "EUR",
          "refunds" => [%{"amount" => total(bank) / 100}]
        })

      {"razorpay", _} ->
        items = Enum.map(made, &razorpay_refund(&1, &1.pay))

        Req.Test.json(conn, %{
          "entity" => "collection",
          "count" => length(items),
          "items" => items
        })

      _ ->
        Req.Test.json(conn, %{})
    end
  end

  # What the provider's refund webhook comes to in billing, for its last refund.
  defp webhook(method, pay, opts \\ []) do
    made = Agent.get(bank(), & &1.made)
    last = List.last(made)
    total = opts[:total] || Enum.sum(Enum.map(made, & &1.amount))

    data =
      case method do
        "stripe" ->
          %{charge_id: "ch_" <> pay, payment_intent_id: pay, amount_refunded_total: total}

        "everypay" ->
          %{charge_id: pay, amount_refunded_total: total}

        _ ->
          %{refund_id: last.id, charge_id: pay, amount_refunded: last.amount, status: "succeeded"}
      end

    capture_log(fn ->
      assert {:ok, _} =
               WebhookProcessor.process(%{
                 event_id: "evt_#{System.unique_integer([:positive])}",
                 provider: String.to_existing_atom(method),
                 type: "refund.created",
                 data: Map.put(data, :currency, "EUR")
               })
    end)
  end

  # -- the invoice ----------------------------------------------------------------

  defp paid(method \\ "stripe", payments \\ [{"100.00", "pi_123"}]) do
    provider(method)
    total = Enum.reduce(payments, Decimal.new(0), &Decimal.add(&2, elem(&1, 0)))
    {:ok, invoice} = Billing.create_invoice(fixture_user(), %{total: total, currency: "EUR"})
    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)

    Enum.reduce(payments, invoice, fn {amount, id}, invoice ->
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
  defp mark(invoice), do: Invoice.refund_pending(stored(invoice))

  defp rows(invoice) do
    Repo.all(
      from(t in Transaction,
        where: t.invoice_uuid == ^invoice.uuid and t.amount < 0,
        order_by: [asc: t.inserted_at, asc: t.uuid]
      )
    )
  end

  defp booked(invoice),
    do: invoice |> rows() |> Enum.map(&(&1.amount |> Decimal.abs() |> Decimal.to_string()))

  defp refund(invoice, attrs) do
    send(
      self(),
      {:log, capture_log(fn -> send(self(), {:answer, do_refund(invoice, attrs)}) end)}
    )

    receive do
      {:answer, answer} -> answer
    end
  end

  defp do_refund(invoice, attrs), do: Billing.refund_at_provider(stored(invoice), attrs)

  # The refund of `amount` whose answer was lost.
  defp lose(invoice, attrs, step \\ :lost) do
    answers([step])
    assert {:error, {:outcome_unknown, _}} = refund(invoice, attrs)
  end

  defp dialog(amount, extra \\ %{}) do
    Map.merge(
      %{
        amount: amount,
        idempotency_key: "dialog-#{System.unique_integer()}",
        key_source: :dialog
      },
      extra
    )
  end

  # Moves the mark's times back.
  defp age(invoice, first, last \\ nil) do
    invoice = stored(invoice)
    at = fn seconds -> DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601() end

    pending =
      invoice.metadata["refund_pending"]
      |> Map.put("first_sent_at", at.(first))
      |> Map.put("last_sent_at", at.(last || first))

    invoice
    |> Ecto.Changeset.change(metadata: Map.put(invoice.metadata, "refund_pending", pending))
    |> Repo.update!()
  end

  defp by_hand(invoice, amount, method \\ "bank", extra \\ %{}) do
    {:ok, row} =
      Billing.record_refund(
        stored(invoice),
        Map.merge(%{amount: amount, payment_method: method, description: "by hand"}, extra),
        nil
      )

    row
  end

  # -- the probe: lost, booked by the webhook, asked again ------------------------

  for method <- ~w(stripe paypal razorpay everypay) do
    describe "#{method}: the webhook books a refund whose answer was lost" do
      test "a repeat without a key of its own sends nothing and names what is recorded" do
        method = unquote(method)
        invoice = paid(method)
        lose(invoice, %{amount: "30.00"})
        webhook(method, "pi_123")
        assert mark(invoice) == nil

        assert {:error, {:refund_already_recorded, held}} = refund(invoice, %{amount: "30.00"})
        assert Decimal.equal?(held.amount, 30)
        assert Errors.message({:refund_already_recorded, held}) =~ "30.00"
        assert made() == [3000]
      end

      test "a repeat under the caller's key is answered with the recorded refund" do
        method = unquote(method)
        invoice = paid(method)
        lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})
        webhook(method, "pi_123")

        assert {:ok, [%{transaction: nil, refund: refund}]} =
                 refund(invoice, %{amount: "30.00", idempotency_key: "job-1"})

        assert Decimal.equal?(refund.amount, 30)
        assert made() == [3000]
        assert booked(invoice) == ["30.00"]
      end

      test "the dialog, open or opened again, is held until it says it is another one" do
        method = unquote(method)
        invoice = paid(method)
        attrs = dialog("30.00")
        lose(invoice, attrs)
        webhook(method, "pi_123")

        assert {:error, {:refund_already_recorded, _}} = refund(invoice, attrs)
        assert {:error, {:refund_already_recorded, held}} = refund(invoice, dialog("30.00"))
        assert made() == [3000]

        assert {:ok, [_]} = refund(invoice, dialog("30.00", %{confirmed_another: held.seen}))
        assert made() == [3000, 3000]
      end
    end
  end

  # -- rule 1: what repeats an unresolved refund ----------------------------------

  describe "while a refund is unresolved" do
    test "a split refund is repeated by its part or by the whole, and says what is left" do
      for again <- ["80.00", "50.00"] do
        Agent.update(bank(), &%{&1 | made: [], seq: 0})
        invoice = paid("stripe", [{"50.00", "pi_a#{again}"}, {"150.00", "pi_b#{again}"}])
        lose(invoice, %{amount: "180.00"})
        assert %{"amount" => part, "requested" => "180.00"} = mark(invoice)
        assert part == "150.00"

        asked = if again == "50.00", do: "150.00", else: "180.00"
        answer = refund(invoice, %{amount: asked})

        if asked == "180.00" do
          assert {:error, {:partially_refunded, [_], {:remaining, left}}} = answer
          assert Decimal.equal?(left, 30)
        else
          assert {:ok, [_]} = answer
        end

        assert made() == [15_000]
      end
    end

    test "the caller's own key that is not the stored one is refused" do
      invoice = paid()
      lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})

      assert refund(invoice, %{amount: "30.00", idempotency_key: "job-2"}) ==
               {:error, :refund_unresolved}

      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      assert made() == [3000]
    end

    test "a dialog's key is new each time and does not count" do
      invoice = paid()
      lose(invoice, dialog("30.00"))

      assert {:ok, [_]} = refund(invoice, dialog("30.00"))
      assert made() == [3000]
    end

    test "the description and reason of the first request are what is sent again" do
      invoice = paid()
      lose(invoice, %{amount: "30.00", description: "first", reason: "requested_by_customer"})
      assert_received {:post, "stripe", _first}

      assert {:ok, [_]} =
               refund(invoice, %{amount: "30.00", description: "second", reason: "duplicate"})

      assert_received {:post, "stripe", body}
      assert URI.decode_query(body)["reason"] == "requested_by_customer"
      assert [row] = rows(invoice)
      assert row.description == "first"
    end

    # -- rule 2 -------------------------------------------------------------------

    test "after another refund was recorded, a repeat asks to be confirmed" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"})
      by_hand(invoice, "5.00")

      assert {:error, {:refund_repeat_unconfirmed, seen}} = refund(invoice, %{amount: "30.00"})
      assert made() == [3000]
      assert mark(invoice)

      # One more lands after what was shown: asked again.
      by_hand(invoice, "1.00")
      confirmed = %{amount: "30.00", confirmed_repeat: seen}
      assert {:error, {:refund_repeat_unconfirmed, seen}} = refund(invoice, confirmed)

      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", confirmed_repeat: seen})
      assert made() == [3000]
      assert mark(invoice) == nil
    end

    # -- rule 6 -------------------------------------------------------------------

    test "a repeat of more than is still paid sends nothing and keeps the mark" do
      invoice = paid("stripe", [{"30.00", "pi_123"}])
      lose(invoice, %{amount: "20.00"}, :unsent)
      by_hand(invoice, "20.00")

      assert refund(invoice, %{amount: "20.00"}) == {:error, :exceeds_paid_amount}
      assert made() == []
      assert mark(invoice)
    end

    test "a repeat on an invoice voided since sends nothing" do
      invoice = paid("stripe", [{"30.00", "pi_123"}])
      lose(invoice, %{amount: "30.00"}, :unsent)
      by_hand(invoice, "30.00")
      assert stored(invoice).status == "void"

      assert {:error, _} = refund(invoice, %{amount: "30.00"})
      assert made() == []
    end

    test "a refusal after the request was repeated keeps the mark" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"}, :unsent)
      lose(invoice, %{amount: "30.00"})

      too_many = fn conn ->
        conn
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => %{"type" => "rate_limit_error"}})
      end

      answers([too_many])
      assert {:error, _} = refund(invoice, %{amount: "30.00"})
      assert mark(invoice)
    end

    test "a refusal of the only request takes the mark off" do
      invoice = paid()

      answers([
        fn conn ->
          conn
          |> Plug.Conn.put_status(429)
          |> Req.Test.json(%{"error" => %{"type" => "rate_limit_error"}})
        end
      ])

      assert {:error, _} = refund(invoice, %{amount: "30.00"})
      assert mark(invoice) == nil
    end

    test "a second request does not write over the first one's mark" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"})
      first = mark(invoice)

      assert refund(invoice, %{amount: "10.00"}) == {:error, :refund_unresolved}
      assert mark(invoice) == first
    end

    test "the mark leaves the rest of the invoice's trail alone" do
      invoice = paid()
      metadata = Map.put(invoice.metadata || %{}, "unbooked_payments", [%{"a" => "b"}])
      invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()

      lose(invoice, %{amount: "30.00"})
      assert stored(invoice).metadata["unbooked_payments"] == [%{"a" => "b"}]

      assert {:ok, [_]} = refund(invoice, %{amount: "30.00"})
      assert stored(invoice).metadata["unbooked_payments"] == [%{"a" => "b"}]
    end

    test "the webhook books it while the request runs, and the answer is lost" do
      invoice = paid()

      answers([
        fn conn ->
          dashboard(3000)
          webhook("stripe", "pi_123")
          Req.Test.transport_error(conn, :timeout)
        end
      ])

      assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "30.00"})
      assert mark(invoice) == nil
    end

    # -- Stripe past 23 hours -----------------------------------------------------

    test "a refund recorded by hand before does not hide that ours is unbooked" do
      invoice = paid()
      by_hand(invoice, "30.00", "stripe")
      lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      age(invoice, 24 * 3600)

      assert refund(invoice, %{amount: "30.00", idempotency_key: "job-1"}) ==
               {:error, :refund_unresolved}

      assert made() == [3000]
    end

    test "Stripe is not asked again when its total cannot be read" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"}, :unsent)
      age(invoice, 24 * 3600)
      total_unreadable()

      assert refund(invoice, %{amount: "30.00"}) == {:error, :refund_unresolved}
      assert made() == []
    end

    test "a repeat renews the wait, not the age of the key" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"}, :unsent)
      age(invoice, 22 * 3600)
      lose(invoice, %{amount: "30.00"}, :unsent)

      pending = mark(invoice)
      {:ok, first, _} = DateTime.from_iso8601(pending["first_sent_at"])
      {:ok, last, _} = DateTime.from_iso8601(pending["last_sent_at"])
      assert DateTime.diff(last, first) > 3600
    end
  end

  # -- rule 3: the caller's own key -----------------------------------------------

  describe "a key of the caller's own" do
    test "found in part: says what is left and sends nothing" do
      invoice = paid("stripe", [{"50.00", "pi_a"}, {"150.00", "pi_b"}])
      lose(invoice, %{amount: "180.00", idempotency_key: "job-1"})
      webhook("stripe", "pi_b")
      assert mark(invoice) == nil

      assert {:error, {:partially_refunded, [], {:remaining, left}}} =
               refund(invoice, %{amount: "180.00", idempotency_key: "job-1"})

      assert Decimal.equal?(left, 30)
      assert made() == [15_000]
    end

    test "counts the part that was sent, whatever the webhook's row says" do
      invoice = paid("stripe", [{"100.00", "pi_old"}, {"50.00", "pi_new"}])
      # 50.00 of 80.00 is lost; the webhook's running total says 60.00.
      lose(invoice, %{amount: "80.00", idempotency_key: "job-1"})
      assert %{"amount" => "50.00", "requested" => "80.00"} = mark(invoice)
      webhook("stripe", "pi_new", total: 6000)
      assert booked(invoice) == ["60.00"]

      assert {:error, {:partially_refunded, [], {:remaining, left}}} =
               refund(invoice, %{amount: "80.00", idempotency_key: "job-1"})

      assert Decimal.equal?(left, 30)
      assert made() == [5000]
    end

    test "with another amount is an error" do
      invoice = paid()
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", idempotency_key: "job-1"})

      assert refund(invoice, %{amount: "10.00", idempotency_key: "job-1"}) ==
               {:error, :refund_key_reused}

      assert made() == [3000]
    end

    test "not on the ledger: it says this is a refund of its own, and is sent" do
      invoice = paid()
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00"})
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", idempotency_key: "job-2"})
      assert made() == [3000, 3000]
    end

    test "on a refund the provider failed: a new key is needed" do
      invoice = paid()
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      [row] = rows(invoice)

      {:ok, _} =
        Billing.reverse_failed_refund(row, %{
          provider: :stripe,
          refund_id: row.provider_transaction_id,
          status: "failed"
        })

      assert refund(invoice, %{amount: "30.00", idempotency_key: "job-1"}) ==
               {:error, :refund_failed_use_new_key}

      # Nor does the failed one hold back a refund without a key.
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00"})
    end
  end

  # -- rule 4: an equal refund without a key --------------------------------------

  describe "an amount already refunded, without a key of one's own" do
    test "is held however old the row is, and whoever recorded it" do
      invoice = paid()
      row = by_hand(invoice, "30.00")

      Repo.update_all(from(t in Transaction, where: t.uuid == ^row.uuid),
        set: [
          inserted_at:
            DateTime.utc_now() |> DateTime.add(-30 * @day) |> DateTime.truncate(:second)
        ]
      )

      assert {:error, {:refund_already_recorded, _}} = refund(invoice, %{amount: "30.00"})
      assert made() == []
      assert {:ok, [_]} = refund(invoice, %{amount: "31.00"})
    end

    test "a refund of everything left is not held" do
      invoice = paid()
      by_hand(invoice, "30.00")
      assert {:ok, [_]} = refund(invoice, %{})
      assert made() == [7000]
    end

    test "one confirmation is for what was shown, not for two refunds" do
      invoice = paid()
      assert {:ok, [_]} = refund(invoice, dialog("30.00"))
      assert {:error, {:refund_already_recorded, held}} = refund(invoice, dialog("30.00"))

      confirmed = dialog("30.00", %{confirmed_another: held.seen})
      assert {:ok, [_]} = refund(invoice, confirmed)
      # A second admin ticked the same box: a newer equal row is there now.
      assert {:error, {:refund_already_recorded, _}} =
               refund(invoice, dialog("30.00", %{confirmed_another: held.seen}))

      assert made() == [3000, 3000]
    end

    test "the split refund's own first part does not hold its second" do
      invoice = paid("stripe", [{"30.00", "pi_a"}, {"30.00", "pi_b"}])
      assert {:ok, [_, _]} = refund(invoice, %{amount: "60.00"})
      assert made() == [3000, 3000]
    end
  end

  # -- rule 7: "it did not go through" --------------------------------------------

  describe "calling a refund not made" do
    test "waits from the last request, whatever its state" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"}, :unsent)

      assert Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"]) ==
               {:error, :refund_unresolved}

      age(invoice, 24 * 3600, 60)

      assert Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"]) ==
               {:error, :refund_unresolved}
    end

    for method <- ~w(stripe razorpay everypay) do
      test "is not believed when #{method} shows a refund the ledger lacks" do
        method = unquote(method)
        invoice = paid(method)
        lose(invoice, %{amount: "30.00"})
        age(invoice, 600)
        key = mark(invoice)["key"]

        assert Billing.confirm_no_refund_made(stored(invoice), key) ==
                 {:error, :refund_found_at_provider}

        assert %{"state" => "not_recorded"} = mark(invoice)
      end
    end

    test "is accepted when the provider shows nothing, or does not answer" do
      for readable <- [true, false] do
        invoice = paid("stripe", [{"100.00", "pi_#{readable}"}])
        lose(invoice, %{amount: "30.00"}, :unsent)
        age(invoice, 600)
        unless readable, do: total_unreadable()

        assert {:ok, _, _} = Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"])
        assert mark(invoice) == nil
      end
    end
  end

  # -- dealt with by an admin -----------------------------------------------------

  describe "a refund an admin dealt with" do
    setup do
      invoice = paid()
      lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      stored(invoice) |> put_state("not_recorded")
      {:ok, _, _} = Billing.dismiss_unrecorded_refund(stored(invoice), mark(invoice)["key"])
      %{invoice: invoice}
    end

    test "still holds back the same amount", %{invoice: invoice} do
      assert {:error, {:refund_already_recorded, _}} = refund(invoice, %{amount: "30.00"})
      assert made() == [3000]
    end

    test "answers its own key", %{invoice: invoice} do
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      assert made() == [3000]
    end

    test "cannot be forged or wiped through a changeset", %{invoice: invoice} do
      changeset = Invoice.changeset(stored(invoice), %{metadata: %{}})
      {:ok, updated} = Repo.update(changeset)
      assert [_] = updated.metadata["refunds_dismissed"]
    end
  end

  # The request of 30.00 under `key` that never arrived, and the admin's word that it
  # did not.
  defp never_arrived(invoice, key) do
    lose(invoice, %{amount: "30.00", idempotency_key: key}, :unsent)
  end

  defp clear(invoice) do
    age(invoice, 600)
    assert {:ok, _, _} = Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"])
    assert mark(invoice) == nil
  end

  defp job(invoice, attrs \\ %{}),
    do: refund(invoice, Map.merge(%{amount: "30.00", idempotency_key: "job-1"}, attrs))

  describe "a caller's key that was called not made" do
    test "is held by a refund recorded before it was cleared" do
      invoice = paid()
      never_arrived(invoice, "job-1")
      by_hand(invoice, "30.00")
      assert {:error, {:refund_repeat_unconfirmed, _}} = job(invoice)
      clear(invoice)

      assert {:error, {:refund_repeat_unconfirmed, _}} = job(invoice)
      assert made() == []
    end

    test "is held by a refund recorded after it was cleared, until confirmed" do
      invoice = paid()
      never_arrived(invoice, "job-1")
      clear(invoice)
      row = by_hand(invoice, "30.00")

      assert {:error, {:refund_repeat_unconfirmed, seen}} = job(invoice)
      assert seen == [row.uuid]
      assert made() == []

      assert {:ok, [_]} = job(invoice, %{confirmed_repeat: seen})
      assert made() == [3000]
    end

    test "is held by a refund an admin dealt with afterwards" do
      invoice = paid()
      never_arrived(invoice, "job-1")
      clear(invoice)
      lose(invoice, dialog("20.00"))
      put_state(stored(invoice), "not_recorded")
      {:ok, _, _} = Billing.dismiss_unrecorded_refund(stored(invoice), mark(invoice)["key"])

      assert {:error, {:refund_repeat_unconfirmed, _}} = job(invoice)
      assert made() == [2000]
    end

    test "is sent again when nothing else was refunded" do
      invoice = paid()
      never_arrived(invoice, "job-1")
      clear(invoice)

      assert {:ok, [_]} = job(invoice)
      assert made() == [3000]
    end

    test "goes by what was there at its last clearing" do
      invoice = paid()
      never_arrived(invoice, "job-1")
      clear(invoice)
      by_hand(invoice, "30.00")
      assert {:error, {:refund_repeat_unconfirmed, seen}} = job(invoice)

      answers([:unsent])
      assert {:error, {:outcome_unknown, _}} = job(invoice, %{confirmed_repeat: seen})
      clear(invoice)

      assert {:ok, [_]} = job(invoice)
      assert made() == [3000]
    end

    test "is not a refund: nothing is held by it, and a lost request keeps its key" do
      # PayPal cannot be asked: an admin may clear a refund that was made.
      invoice = paid("paypal")
      lose(invoice, %{amount: "30.00"})
      clear(invoice)

      assert {:ok, [_]} = refund(invoice, %{amount: "30.00"})
      assert made() == [3000]
    end

    test "is not a refund for the dialog either" do
      invoice = paid()
      never_arrived(invoice, "job-1")
      clear(invoice)

      assert {:ok, [_]} = refund(invoice, dialog("30.00"))
    end
  end

  # -- the key of a request without one -------------------------------------------

  describe "the default key" do
    test "stays as it was while the payment's total shows every refund" do
      invoice = paid()
      assert {:ok, [_]} = refund(invoice, %{amount: "30.00"})
      lose(invoice, %{amount: "20.00"}, :unsent)

      payment =
        Repo.get_by!(Transaction, invoice_uuid: invoice.uuid, provider_transaction_id: "pi_123")

      assert mark(invoice)["key"] == "pkb-refund:#{payment.uuid}:30.00:20.00"
    end

    test "another method's record by hand leaves a lost request its key" do
      # PayPal cannot be asked: an admin may clear a refund that was made.
      invoice = paid("paypal")
      lose(invoice, %{amount: "30.00"})
      clear(invoice)
      by_hand(invoice, "10.00")

      assert {:ok, [_]} = refund(invoice, %{amount: "30.00"})
      assert made() == [3000]
    end

    for method <- ~w(stripe paypal razorpay) do
      test "#{method}: everything left is a new refund after half was recorded by hand" do
        method = unquote(method)
        invoice = paid(method)
        lose(invoice, %{amount: "50.00"})
        by_hand(invoice, "50.00", method)
        assert mark(invoice) == nil

        assert {:ok, [%{transaction: %Transaction{}}]} = refund(invoice, %{})
        assert made() == [5000, 5000]
        assert booked(invoice) == ["50.00", "50.00"]
      end
    end

    test "one more, confirmed without a key, is made after a hand record" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"})
      by_hand(invoice, "30.00", "stripe")

      assert {:error, {:refund_already_recorded, held}} = refund(invoice, %{amount: "30.00"})

      assert {:ok, [%{transaction: %Transaction{}}]} =
               refund(invoice, %{amount: "30.00", confirmed_another: held.seen})

      assert made() == [3000, 3000]
    end

    test "one more, confirmed without a key, is made after one dealt with" do
      invoice = paid()
      lose(invoice, %{amount: "30.00"})
      put_state(stored(invoice), "not_recorded")
      {:ok, _, _} = Billing.dismiss_unrecorded_refund(stored(invoice), mark(invoice)["key"])

      assert {:error, {:refund_already_recorded, held}} = refund(invoice, %{amount: "30.00"})

      assert {:ok, [_]} = refund(invoice, %{amount: "30.00", confirmed_another: held.seen})
      assert made() == [3000, 3000]
    end
  end

  # -- a split refund, part of which failed ----------------------------------------

  test "a split refund with one part failed says what is left, all failed asks a new key" do
    invoice = paid("stripe", [{"30.00", "pi_old"}, {"50.00", "pi_new"}])
    attrs = %{amount: "80.00", idempotency_key: "job-1"}
    assert {:ok, [_, _]} = refund(invoice, attrs)
    rows = rows(invoice)

    fail = fn amount ->
      row = Enum.find(rows, &Decimal.equal?(Decimal.abs(&1.amount), amount))

      {:ok, _} =
        Billing.reverse_failed_refund(row, %{
          provider: :stripe,
          refund_id: row.provider_transaction_id,
          status: "failed"
        })
    end

    fail.(30)
    assert {:error, {:partially_refunded, [], {:remaining, left}}} = refund(invoice, attrs)
    assert Decimal.equal?(left, 30)

    fail.(50)
    assert refund(invoice, attrs) == {:error, :refund_failed_use_new_key}
    assert made() == [5000, 3000]
  end

  # -- "not made" against the provider's total -------------------------------------------

  for method <- ~w(stripe everypay) do
    describe "calling a refund not made at #{method}, by its total" do
      test "is accepted when what is unbooked there is less than ours" do
        invoice = paid(unquote(method))
        lose(invoice, %{amount: "30.00"}, :unsent)
        dashboard(1000)

        clear(invoice)
      end

      # A record by hand that the provider does not have must not hide our refund.
      test "is refused when the ledger holds more than the provider and ours is there" do
        method = unquote(method)
        invoice = paid(method)
        by_hand(invoice, "40.00", method)
        lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})
        age(invoice, 600)

        assert Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"]) ==
                 {:error, :refund_found_at_provider}
      end

      test "is accepted when the provider has just what was recorded by hand" do
        method = unquote(method)
        invoice = paid(method)
        by_hand(invoice, "30.00", method)
        dashboard(3000)
        lose(invoice, %{amount: "30.00", idempotency_key: "job-1"}, :unsent)

        clear(invoice)
      end

      test "is accepted when the provider shows nothing, whatever was recorded" do
        method = unquote(method)
        invoice = paid(method)
        by_hand(invoice, "40.00", method)
        lose(invoice, %{amount: "30.00", idempotency_key: "job-1"}, :unsent)

        clear(invoice)
      end

      test "is refused when ours is there beside a record the provider does not have" do
        method = unquote(method)
        invoice = paid(method)
        lose(invoice, %{amount: "30.00"})
        by_hand(invoice, "20.00", method)
        age(invoice, 600)

        assert Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"]) ==
                 {:error, :refund_found_at_provider}
      end
    end
  end

  test "EveryPay: a payment with only the published amounts holds a made refund" do
    Settings.update_setting("billing_everypay_account_currency", "EUR")
    on_exit(fn -> Settings.update_setting("billing_everypay_account_currency", "") end)
    invoice = paid("everypay")
    lose(invoice, %{amount: "30.00"})
    age(invoice, 600)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "payment_reference" => "pi_123",
        "payment_state" => "refunded",
        "initial_amount" => 100.0,
        "standing_amount" => 70.0
      })
    end)

    assert Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"]) ==
             {:error, :refund_found_at_provider}

    assert %{"state" => "not_recorded"} = mark(invoice)
  end

  # Neither the answer nor the settings name a currency: the invoice's is assumed.
  test "EveryPay: without a currency anywhere a made refund is still held" do
    invoice = paid("everypay")
    lose(invoice, %{amount: "30.00"})
    age(invoice, 600)

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "payment_reference" => "pi_123",
        "payment_state" => "refunded",
        "initial_amount" => 100.0,
        "standing_amount" => 70.0
      })
    end)

    assert Billing.confirm_no_refund_made(stored(invoice), mark(invoice)["key"]) ==
             {:error, :refund_found_at_provider}
  end

  # -- a repeat answered with the refund the ledger already counts ----------------

  describe "a repeat answered with a refund that gets no row" do
    test "keeps the request's key, so that the next one is not sent" do
      invoice = paid()
      # A record by hand holds the amount already: nothing of the replay is booked.
      by_hand(invoice, "30.00", "stripe")
      lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})

      assert {:ok, [%{transaction: nil}]} = job(invoice)
      assert mark(invoice) == nil
      assert [%{"request_key" => "job-1"}] = stored(invoice).metadata["refunds_dismissed"]

      flush_posts()
      assert {:ok, [_]} = job(invoice)
      refute_received {:post, _, _}
    end

    test "keeps nothing when a row already carries the key" do
      invoice = paid()
      lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})

      # The webhook books it while the repeat runs.
      answers([
        fn conn ->
          webhook("stripe", "pi_123")

          conn
          |> Plug.Conn.put_resp_header("idempotent-replayed", "true")
          |> Req.Test.json(answer("stripe", List.last(Agent.get(bank(), & &1.made)), "pi_123", 0))
        end
      ])

      assert {:ok, [%{transaction: nil}]} = job(invoice)
      assert mark(invoice) == nil
      refute stored(invoice).metadata["refunds_dismissed"]
    end

    for method <- ["stripe", "everypay"], key <- [nil, "job-1"] do
      test "#{method}: keeps nothing when the webhook booked it first, key #{inspect(key)}" do
        method = unquote(method)
        invoice = paid(method)

        answers([
          fn conn ->
            dashboard(3000)
            webhook(method, "pi_123")
            last = List.last(Agent.get(bank(), & &1.made))
            Req.Test.json(conn, answer(method, last, "pi_123", 3000))
          end
        ])

        attrs = %{amount: "30.00", idempotency_key: unquote(key)}
        assert {:ok, [%{transaction: nil}]} = refund(invoice, attrs)
        assert mark(invoice) == nil
        refute stored(invoice).metadata["refunds_dismissed"]
      end
    end

    # The webhook's row carries the refund's id: the entry must not count it again.
    test "leaves the default key alone when a row already has the refund's id" do
      invoice = paid("paypal")
      lost_before_update(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      webhook("paypal", "pi_123")
      unstamp(invoice)

      assert {:ok, [%{transaction: nil}]} = job(invoice)
      assert [%{"request_key" => "job-1"} = entry] = stored(invoice).metadata["refunds_dismissed"]
      refute entry["provider"]

      assert {:ok, [_]} = refund(invoice, %{amount: "20.00"})
      refute List.last(Agent.get(bank(), & &1.made)).key =~ ":n"
    end

    for method <- ["stripe", "paypal", "razorpay"], first <- [:keyed, :keyless] do
      test "#{method}: requests lost before the update are made once each, #{first} first" do
        method = unquote(method)
        invoice = paid(method)
        keyed = %{amount: "30.00", idempotency_key: "job-1"}
        keyless = %{amount: "20.00"}
        lost_before_update(invoice, keyed)
        webhook(method, "pi_123")
        unstamp(invoice)
        lost_before_update(invoice, keyless)

        order =
          if unquote(first) == :keyed, do: [keyed, keyless], else: [keyless, keyed]

        Enum.each(order, &refund(invoice, &1))

        assert Enum.sort(made()) == [2000, 3000]
      end
    end

    # The rows that appeared during the call are less than what was asked for: they
    # are another refund, not ours.
    test "keeps a request without a key when only another refund was booked meanwhile" do
      invoice = paid()
      by_hand(invoice, "40.00", "stripe")
      attrs = %{amount: "30.00"}
      lose(invoice, attrs)

      answers([
        fn conn ->
          ours = List.first(Agent.get(bank(), & &1.made))
          dashboard(2000)
          webhook("stripe", "pi_123")

          conn
          |> Plug.Conn.put_resp_header("idempotent-replayed", "true")
          |> Req.Test.json(answer("stripe", ours, "pi_123", 0))
        end
      ])

      assert {:ok, [%{transaction: nil}]} = refund(invoice, attrs)
      assert [%{"amount" => "30.00"}] = stored(invoice).metadata["refunds_dismissed"]
      assert {:error, {:refund_already_recorded, _}} = refund(invoice, attrs)
      assert made() == [3000, 2000]
    end

    test "keeps the earlier entries beside the new one" do
      invoice = paid()
      by_hand(invoice, "60.00", "stripe")

      for key <- ["job-1", "job-2"] do
        lose(invoice, %{amount: "30.00", idempotency_key: key})
        assert {:ok, [%{transaction: nil}]} = job(invoice, %{idempotency_key: key})
      end

      assert ["job-1", "job-2"] =
               Enum.map(stored(invoice).metadata["refunds_dismissed"], & &1["request_key"])
    end

    test "does not take a row that was there before for the one of this request" do
      invoice = paid()
      dashboard(4000)
      webhook("stripe", "pi_123")
      by_hand(invoice, "30.00", "stripe")
      lose(invoice, %{amount: "20.00"})

      assert {:ok, [%{transaction: nil}]} = refund(invoice, %{amount: "20.00"})
      assert [%{"amount" => "20.00"}] = stored(invoice).metadata["refunds_dismissed"]
    end

    # The entry is what tells the next refund of the same size from the lost one: its
    # default key counts it, or the provider answers with the old refund again.
    test "gives one more refund of the same amount a key of its own" do
      invoice = paid()
      by_hand(invoice, "30.00", "stripe")
      attrs = %{amount: "30.00"}
      assert {:error, {:refund_already_recorded, held}} = refund(invoice, attrs)
      lose(invoice, Map.put(attrs, :confirmed_another, held.seen))
      assert {:ok, [%{transaction: nil}]} = refund(invoice, attrs)

      assert {:error, {:refund_already_recorded, held}} = refund(invoice, attrs)

      assert {:ok, [%{transaction: %Transaction{}}]} =
               refund(invoice, Map.put(attrs, :confirmed_another, held.seen))

      assert made() == [3000, 3000]
    end

    test "keeps the part of a split refund, whose other part has a row" do
      invoice = paid("stripe", [{"100.00", "pi_x"}, {"30.00", "pi_old"}, {"50.00", "pi_new"}])
      by_hand(invoice, "80.00", "stripe")
      attrs = %{amount: "80.00", idempotency_key: "job-1"}
      answers([:ok, :lost])
      assert {:error, {:partially_refunded, [_], _}} = refund(invoice, attrs)

      assert {:ok, [%{transaction: nil}]} = refund(invoice, attrs)
      assert {:ok, _both} = refund(invoice, attrs)
      assert made() == [5000, 3000]
    end
  end

  # The fields EveryPay's published description of a payment has: no currency.
  test "EveryPay: a total it cannot give is unknown, not zero" do
    provider("everypay")

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "payment_reference" => "pi_123",
        "payment_state" => "refunded",
        "initial_amount" => 100.0,
        "standing_amount" => 70.0
      })
    end)

    assert {:error, :no_currency} = Providers.refunded_total(:everypay, "pi_123")

    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))

    capture_log(fn ->
      assert {:error, _} = Providers.refunded_total(:everypay, "pi_123")
    end)
  end

  # -- a refund that failed at Razorpay --------------------------------------------

  describe "a refund that failed at Razorpay" do
    test "does not count as made" do
      invoice = paid("razorpay")
      lose(invoice, %{amount: "30.00"})
      fails_at_provider()

      clear(invoice)
    end

    test "is answered as failed on a repeat, books nothing and takes the mark off" do
      invoice = paid("razorpay")
      lose(invoice, %{amount: "30.00", idempotency_key: "job-1"})
      fails_at_provider()

      assert job(invoice) == {:error, :refund_failed_use_new_key}
      assert mark(invoice) == nil
      assert rows(invoice) == []

      assert {:ok, [_]} = job(invoice, %{idempotency_key: "job-2"})
      assert booked(invoice) == ["30.00"]
    end
  end

  # -- lines the reviewer's mutants went through -----------------------------------

  describe "a split refund" do
    test "whose last part is repeated by the whole is not reported short" do
      invoice = paid("stripe", [{"30.00", "pi_old"}, {"50.00", "pi_new"}])
      answers([:ok, :lost])
      attrs = %{amount: "80.00", idempotency_key: "job-1"}
      assert {:error, {:partially_refunded, [_], _}} = refund(invoice, attrs)

      assert {:ok, [_]} = refund(invoice, attrs)
    end

    test "holds back the whole that was asked for, and the part that was sent" do
      invoice = paid("stripe", [{"100.00", "pi_old"}, {"50.00", "pi_new"}])
      # 50.00 of 80.00 is lost; the webhook books 60.00.
      lose(invoice, %{amount: "80.00"})
      webhook("stripe", "pi_new", total: 6000)

      assert {:error, {:refund_already_recorded, _}} = refund(invoice, %{amount: "80.00"})
      assert {:error, {:refund_already_recorded, _}} = refund(invoice, %{amount: "50.00"})
      assert made() == [5000]
    end

    test "stops when less is left paid than the next part" do
      invoice = paid("stripe", [{"30.00", "pi_old"}, {"50.00", "pi_new"}])

      answers([
        fn conn ->
          by_hand(invoice, "20.00")

          Req.Test.json(
            conn,
            answer("stripe", %{id: "re_first", amount: 5000}, "pi_new", 5000)
          )
        end
      ])

      assert {:error, {:partially_refunded, [_], :exceeds_paid_amount}} =
               refund(invoice, %{amount: "80.00"})

      assert mark(invoice) == nil
    end
  end

  test "a repeat sent while the provider was asked leaves the mark" do
    invoice = paid()
    lose(invoice, %{amount: "30.00"}, :unsent)
    age(invoice, 600)
    key = mark(invoice)["key"]

    Req.Test.stub(__MODULE__, fn conn ->
      # More than the wait ago, so only the change of the time tells.
      age(invoice, 600, 400)

      Req.Test.json(conn, %{
        "id" => "pi_123",
        "object" => "payment_intent",
        "currency" => "eur",
        "latest_charge" => %{"object" => "charge", "amount_refunded" => 0, "currency" => "eur"}
      })
    end)

    assert Billing.confirm_no_refund_made(stored(invoice), key) == {:error, :refund_unresolved}
    assert mark(invoice)["key"] == key
  end

  test "Stripe: an amount in a currency billing cannot read is not a refusal" do
    invoice = paid()

    answers([
      fn conn ->
        Req.Test.json(conn, %{
          "id" => "re_odd",
          "object" => "refund",
          "amount" => 3000,
          "currency" => "zzz",
          "status" => "succeeded"
        })
      end
    ])

    assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "30.00"})
    assert mark(invoice)
  end

  # "Everything left" under a key that is on the ledger gets the recorded refund: a
  # job repeats its own request this way.
  test "a caller's recorded key asked again without an amount gets the recorded refund" do
    invoice = paid()
    assert {:ok, [_]} = refund(invoice, %{idempotency_key: "job-1"})
    assert {:ok, [_]} = refund(invoice, %{idempotency_key: "job-1"})
    assert made() == [10_000]
  end

  # A request whose answer was lost under the release that kept no mark of it.
  defp lost_before_update(invoice, attrs) do
    lose(invoice, attrs)
    stored = stored(invoice)

    stored
    |> Ecto.Changeset.change(metadata: Map.delete(stored.metadata, "refund_pending"))
    |> Repo.update!()
  end

  # The webhook's row as that release wrote it: nothing of the request on it.
  defp unstamp(invoice) do
    from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid and t.amount < 0)
    |> Repo.all()
    |> Enum.each(fn row ->
      data =
        Map.drop(
          row.provider_data,
          ~w(request_key key_source requested_amount part_amount part_payment_uuid)
        )

      row |> Ecto.Changeset.change(provider_data: data) |> Repo.update!()
    end)
  end

  defp flush_posts do
    receive do
      {:post, _, _} -> flush_posts()
    after
      0 -> :ok
    end
  end

  defp put_state(invoice, state) do
    metadata = put_in(invoice.metadata, ["refund_pending", "state"], state)
    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  # -- providers ------------------------------------------------------------------

  test "PayPal: an error page that is not JSON is an unknown outcome" do
    invoice = paid("paypal")

    answers([
      fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(502, "<html>bad gateway</html>")
      end
    ])

    assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "30.00"})
    assert %{"state" => "unknown"} = mark(invoice)
  end

  test "Stripe: an amount that cannot be read is not a refusal" do
    invoice = paid()

    answers([
      fn conn ->
        Req.Test.json(conn, %{
          "id" => "re_odd",
          "object" => "refund",
          "amount" => "ten",
          "currency" => "eur",
          "status" => "succeeded"
        })
      end
    ])

    assert {:error, {:outcome_unknown, _}} = refund(invoice, %{amount: "30.00"})
    assert mark(invoice)
  end

  test "Razorpay: a link it does not know is said so" do
    provider("razorpay")

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "error" => %{
          "code" => "BAD_REQUEST_ERROR",
          "description" => "The id provided does not exist"
        }
      })
    end)

    capture_log(fn ->
      assert Providers.expire_checkout_session(:razorpay, "plink_gone") ==
               {:error, :checkout_not_found}
    end)
  end

  test "Razorpay: a link asked about with the provider off is not called unclosable" do
    Settings.update_setting("billing_razorpay_enabled", "false")

    assert Providers.expire_checkout_session(:razorpay, "plink_1") ==
             {:error, :provider_not_available}
  end

  test "Razorpay: an old order session cannot be closed, on or off" do
    for on <- ["true", "false"] do
      Settings.update_setting("billing_razorpay_enabled", on)
      assert Providers.expire_checkout_session(:razorpay, "order_1") == {:error, :not_supported}
    end
  end

  test "the mark leaves the rest of the invoice's metadata alone" do
    invoice = paid()
    kept = %{"note" => "x", "checkout" => %{"provider_session_id" => "cs_1"}}

    invoice
    |> Ecto.Changeset.change(metadata: Map.merge(invoice.metadata, kept))
    |> Repo.update!()

    lose(invoice, %{amount: "30.00"}, :unsent)

    assert Map.take(stored(invoice).metadata, ["note", "checkout"]) == kept
  end

  test "a further payment is not marked over a refund another request left unresolved" do
    invoice = paid("stripe", [{"50.00", "pi_old"}, {"50.00", "pi_123"}])
    test_pid = self()

    old =
      Repo.get_by!(Transaction, invoice_uuid: invoice.uuid, provider_transaction_id: "pi_old")

    # While the first payment's refund is being answered, the invoice gets a mark
    # that is not this request's.
    Req.Test.stub(__MODULE__, fn conn ->
      current = stored(invoice)

      # Another request's: of the other payment, so this refund does not settle it.
      foreign =
        Map.merge(current.metadata["refund_pending"], %{
          "key" => "theirs",
          "payment_uuid" => old.uuid,
          "amount" => "1.00"
        })

      send(test_pid, {:sent, foreign})

      current
      |> Ecto.Changeset.change(metadata: Map.put(current.metadata, "refund_pending", foreign))
      |> Repo.update!()

      Req.Test.json(conn, %{
        "id" => "re_first",
        "object" => "refund",
        "amount" => 5000,
        "currency" => "eur",
        "status" => "succeeded",
        "payment_intent" => "pi_123"
      })
    end)

    assert {:error, {:partially_refunded, [_], :refund_unresolved}} =
             refund(invoice, %{amount: "80.00"})

    assert_received {:sent, foreign}
    assert mark(invoice) == foreign
    refute_received {:sent, _}
  end
end
