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
      "status" => "processed"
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

    for method <- ~w(stripe razorpay) do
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
