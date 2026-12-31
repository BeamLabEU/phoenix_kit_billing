defmodule PhoenixKitBilling.Providers.RazorpayCheckoutTest do
  @moduledoc """
  A Razorpay hosted checkout is a payment link: the link's id is what billing keeps,
  and cancelling the link is how the session is closed before the money is taken
  another way.
  """

  use PhoenixKitBilling.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice, Providers, Transaction}
  alias PhoenixKitBilling.Providers.Razorpay
  alias PhoenixKitBilling.WebhookProcessor

  import Ecto.Query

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

  # `cancel` answers the cancellation, `link` the read of the link.
  defp razorpay(opts \\ []) do
    test_pid = self()
    cancel = Keyword.get(opts, :cancel, &Req.Test.json(&1, %{"status" => "cancelled"}))
    link = Keyword.get(opts, :link, &Req.Test.json(&1, %{"status" => "created"}))

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      body = if body == "", do: %{}, else: Jason.decode!(body)
      send(test_pid, {:razorpay, conn.method, conn.request_path, body})

      case {conn.method, conn.request_path} do
        {"POST", "/v1/orders"} ->
          Req.Test.json(conn, %{"id" => "order_ours", "amount" => 3000, "currency" => "EUR"})

        {"POST", "/v1/payment_links"} ->
          Req.Test.json(conn, %{
            "id" => "plink_1",
            "short_url" => "https://rzp.io/i/abc",
            "status" => "created",
            "expire_by" => body["expire_by"]
          })

        {"POST", "/v1/payment_links/" <> _cancel} ->
          cancel.(conn)

        {"GET", "/v1/payment_links/" <> _id} ->
          link.(conn)
      end
    end)
  end

  defp refused(description) do
    fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "error" => %{"code" => "BAD_REQUEST_ERROR", "description" => description}
      })
    end
  end

  defp status(status), do: &Req.Test.json(&1, %{"status" => status})

  defp sent_invoice do
    {:ok, invoice} =
      Billing.create_invoice(fixture_user(), %{total: Decimal.new("30.00"), currency: "EUR"})

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)
    invoice
  end

  defp with_link(invoice) do
    razorpay()

    assert {:ok, "https://rzp.io/i/abc"} =
             Billing.create_checkout_session(invoice, :razorpay,
               success_url: "https://shop.test/done"
             )

    flush()
    stored(invoice)
  end

  defp flush do
    receive do
      {:razorpay, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp stored(invoice), do: Repo.get!(Invoice, invoice.uuid)
  defp checkout(invoice), do: stored(invoice).metadata["checkout"]

  defp payments(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid and t.amount > 0))
  end

  describe "a payment link" do
    test "is recorded by its own id, with a reference of at most 40 characters" do
      invoice = sent_invoice()
      razorpay()

      assert {:ok, _url} =
               Billing.create_checkout_session(invoice, :razorpay,
                 success_url: "https://shop.test/done"
               )

      assert %{"provider_session_id" => "plink_1", "provider" => "razorpay"} = checkout(invoice)

      assert_received {:razorpay, "POST", "/v1/payment_links", %{"reference_id" => reference}}
      hex = String.replace(invoice.uuid, "-", "")
      assert String.starts_with?(reference, hex)
      assert String.length(reference) <= 40
      assert String.length(reference) > String.length(hex)
    end

    test "is cancelled to close the session" do
      razorpay()

      assert :ok = Providers.expire_checkout_session(:razorpay, "plink_1")
      assert_received {:razorpay, "POST", "/v1/payment_links/plink_1/cancel", _}
      refute_received {:razorpay, "GET", _, _}
    end

    test "that refuses the cancel is read: paid, closed already or still open" do
      for {status, expected} <- [
            {"paid", {:error, :checkout_completed}},
            {"partially_paid", {:error, :checkout_completed}},
            {"expired", :ok},
            {"cancelled", :ok},
            {"created", {:error, "cannot cancel"}}
          ] do
        razorpay(cancel: refused("cannot cancel"), link: status(status))

        capture_log(fn ->
          assert Razorpay.expire_checkout_session("plink_1") == expected, status
        end)
      end
    end

    test "that can neither be cancelled nor read is not called closed" do
      razorpay(
        cancel: &Req.Test.transport_error(&1, :timeout),
        link: &Plug.Conn.send_resp(&1, 500, "down")
      )

      capture_log(fn ->
        assert {:error, _} = Razorpay.expire_checkout_session("plink_1")
      end)
    end

    test "kept before this as its order id cannot be closed, and nothing is asked" do
      razorpay()

      assert {:error, :not_supported} = Razorpay.expire_checkout_session("order_1")
      refute_received {:razorpay, _, _, _}
    end
  end

  describe "an invoice with an open link" do
    test "has it cancelled when the money is recorded another way" do
      invoice = with_link(sent_invoice())
      razorpay()

      assert {:ok, _} = Billing.record_payment(invoice, %{amount: "30.00"}, nil)

      assert_received {:razorpay, "POST", "/v1/payment_links/plink_1/cancel", _}
      assert %{"closed_reason" => "payment_received"} = checkout(invoice)
    end

    # The shape in Razorpay's `payment_link.paid` / `order.paid` examples: the order
    # is the link's own, and the link's notes are on it.
    test "is paid through the link, and left with nothing to check" do
      invoice = with_link(sent_invoice())
      razorpay(cancel: refused("already paid"), link: status("paid"))

      {:ok, event} =
        Providers.handle_webhook_event(:razorpay, %{
          "event" => "order.paid",
          "event_id" => "evt_1",
          "payload" => %{
            "order" => %{
              "entity" => %{
                "id" => "order_of_link",
                "amount_paid" => 3000,
                "currency" => "EUR",
                "notes" => %{"invoice_uuid" => invoice.uuid}
              }
            },
            "payment" => %{"entity" => %{"id" => "pay_1", "order_id" => "order_of_link"}}
          }
        })

      capture_log(fn -> assert {:ok, _} = WebhookProcessor.process(event) end)

      assert [_] = payments(invoice)
      stored = stored(invoice)
      assert stored.status == "paid"
      assert Invoice.payment_uncertain(stored) == nil
      assert is_binary(checkout(invoice)["closed_at"])
    end
  end
end
