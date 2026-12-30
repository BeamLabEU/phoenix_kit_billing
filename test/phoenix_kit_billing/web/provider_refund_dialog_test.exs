defmodule PhoenixKitBilling.Web.ProviderRefundDialogTest do
  @moduledoc """
  The admin refund dialog with a provider chosen: the refund is made at the
  provider (`refund_at_provider/3`), over a stubbed Stripe, under one
  idempotency key per opening of the dialog.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice, Transaction}
  alias PhoenixKitBilling.Test.Repo

  import Ecto.Query

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    Repo.delete_all(Currency)

    {:ok, _eur} =
      Billing.create_currency(%{
        code: "EUR",
        name: "Euro",
        symbol: "€",
        is_default: true,
        exchange_rate: "1.0"
      })

    test_pid = self()

    # Stripe answers a repeated key with the refund it already made.
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      send(test_pid, {:stripe_refund, params, key})

      Req.Test.json(conn, %{
        "id" => "re_" <> Integer.to_string(:erlang.phash2(key)),
        "object" => "refund",
        "amount" => String.to_integer(params["amount"]),
        "currency" => "eur",
        "status" => "succeeded",
        "charge" => "ch_1",
        "payment_intent" => "pi_123"
      })
    end)

    admin = fixture_user()
    {:ok, conn: put_test_scope(conn, fake_scope(user_uuid: admin.uuid, email: admin.email))}
  end

  defp paid_invoice do
    {:ok, invoice} =
      Billing.create_invoice(fixture_user(), %{total: Decimal.new("30.00"), currency: "EUR"})

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)

    {:ok, _} =
      Billing.record_payment(
        invoice,
        %{
          amount: "30.00",
          payment_method: "stripe",
          provider_transaction_id: "pi_123",
          provider_data: %{"payment_intent_id" => "pi_123"}
        },
        nil
      )

    Repo.get!(Invoice, invoice.uuid)
  end

  defp refund_rows(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid and t.amount < 0))
  end

  defp age_pending(invoice) do
    invoice = Repo.get!(Invoice, invoice.uuid)
    at = DateTime.utc_now() |> DateTime.add(-600, :second) |> DateTime.to_iso8601()
    metadata = put_in(invoice.metadata, ["refund_pending", "last_sent_at"], at)

    invoice |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  test "a refund submitted twice from one dialog is made at Stripe once", %{conn: conn} do
    invoice = paid_invoice()
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{"amount" => "10.00", "payment_method" => "stripe", "description" => "late cancel"}
    render_change(view, "update_refund_form", params)
    assert render(view) =~ "refund-at-provider-note"

    render_hook(view, "record_refund", %{})
    # The same submit reaching the server again (a double click).
    render_hook(view, "record_refund", %{})

    assert_received {:stripe_refund, %{"amount" => "1000"}, key}
    refute_received {:stripe_refund, _, _}
    assert key =~ "pkb-admin-refund:"
    assert has_element?(view, "#flash-info")
    refute has_element?(view, "#flash-error")

    assert [row] = refund_rows(invoice)
    assert Decimal.equal?(row.amount, Decimal.new("-10.00"))
    assert Decimal.equal?(Repo.get!(Invoice, invoice.uuid).paid_amount, Decimal.new("20.00"))

    # A new opening of the dialog is a new refund: of an equal amount, once confirmed.
    view |> element("button[phx-click=open_refund_modal]") |> render_click()
    render_change(view, "update_refund_form", params)

    assert render_hook(view, "record_refund", %{}) =~
             "A refund of 10.00 is already recorded on this invoice."

    refute_received {:stripe_refund, _, _}
    assert render(view) =~ "This is one more refund"

    view |> form("#invoice-refund-form", %{"refund_confirmed" => "true"}) |> render_submit()

    assert_received {:stripe_refund, %{"amount" => "1000"}, other_key}
    assert other_key != key
    assert length(refund_rows(invoice)) == 2
  end

  test "after a lost answer the same amount is retried under the same key, a new amount is not",
       %{conn: conn} do
    invoice = paid_invoice()
    test_pid = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    # The first answer is lost (Stripe made the refund, billing saw an error).
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      send(test_pid, {:stripe_refund, params, key})

      if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0 do
        conn
        |> Plug.Conn.put_status(500)
        |> Req.Test.json(%{"error" => %{"type" => "api_error", "message" => "lost"}})
      else
        Req.Test.json(conn, %{
          "id" => "re_" <> Integer.to_string(:erlang.phash2(key)),
          "object" => "refund",
          "amount" => String.to_integer(params["amount"]),
          "currency" => "eur",
          "status" => "succeeded",
          "charge" => "ch_1",
          "payment_intent" => "pi_123"
        })
      end
    end)

    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{"amount" => "10.00", "payment_method" => "stripe", "description" => "late cancel"}
    render_change(view, "update_refund_form", params)
    render_hook(view, "record_refund", %{})
    render_change(view, "update_refund_form", %{params | "amount" => "10"})
    render_hook(view, "record_refund", %{})

    assert_received {:stripe_refund, _, key}
    assert_received {:stripe_refund, _, ^key}
    refute has_element?(view, "#flash-error")

    view |> element("button[phx-click=open_refund_modal]") |> render_click()
    render_change(view, "update_refund_form", %{params | "amount" => "5.00"})
    render_hook(view, "record_refund", %{})
    assert_received {:stripe_refund, %{"amount" => "500"}, other}
    assert other != key
  end

  test "after a refusal the same dialog asks again under a new key", %{conn: conn} do
    invoice = paid_invoice()
    test_pid = self()
    {:ok, refused_key} = Agent.start_link(fn -> nil end)

    # Stripe keeps a refusal with its key: the same key gets it back.
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      key = conn |> Plug.Conn.get_req_header("idempotency-key") |> List.first()
      send(test_pid, {:stripe_refund, params, key})

      if Agent.get_and_update(refused_key, &{(&1 || key) == key, &1 || key}) do
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{
          "error" => %{"type" => "invalid_request_error", "code" => "balance_insufficient"}
        })
      else
        Req.Test.json(conn, %{
          "id" => "re_" <> Integer.to_string(:erlang.phash2(key)),
          "object" => "refund",
          "amount" => String.to_integer(params["amount"]),
          "currency" => "eur",
          "status" => "succeeded",
          "charge" => "ch_1",
          "payment_intent" => "pi_123"
        })
      end
    end)

    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{"amount" => "10.00", "payment_method" => "stripe", "description" => "late cancel"}
    render_change(view, "update_refund_form", params)
    render_hook(view, "record_refund", %{})
    assert refund_rows(invoice) == []

    render_hook(view, "record_refund", %{})

    assert_received {:stripe_refund, _, first}
    assert_received {:stripe_refund, _, second}
    refute second == first
    assert [_] = refund_rows(invoice)
  end

  test "a refund with no answer is shown on the page and blocks another until checked",
       %{conn: conn} do
    invoice = paid_invoice()
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))

    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    refute has_element?(view, "#invoice-refund-pending")
    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{"amount" => "10.00", "payment_method" => "stripe", "description" => "late cancel"}
    render_change(view, "update_refund_form", params)
    render_hook(view, "record_refund", %{})

    assert has_element?(view, "#invoice-refund-pending")
    assert render(view) =~ "A refund of 10.00 EUR through Stripe has no confirmed outcome"

    render_change(view, "update_refund_form", %{params | "amount" => "5.00"})
    assert render_hook(view, "record_refund", %{}) =~ "An earlier refund on this invoice"

    # Five minutes on, the request is no longer taken to be running.
    assert has_element?(view, "#invoice-refund-wait")
    refute has_element?(view, "#invoice-confirm-no-refund")
    age_pending(invoice)
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    %{"key" => key} = Invoice.refund_pending(Repo.get!(Invoice, invoice.uuid))

    # Without the tick nothing is cleared.
    render_hook(view, "confirm_no_refund", %{"key" => key})
    assert Invoice.refund_pending(Repo.get!(Invoice, invoice.uuid))

    view
    |> form("#invoice-confirm-no-refund", %{"checked" => "true"})
    |> render_submit()

    refute has_element?(view, "#invoice-refund-pending")
    assert Invoice.refund_pending(Repo.get!(Invoice, invoice.uuid)) == nil

    row =
      assert_activity_logged("billing.refund_not_made_confirmed",
        resource_uuid: invoice.uuid,
        metadata_has: %{"amount" => "10.00", "currency" => "EUR", "provider" => "stripe"}
      )

    assert row.actor_uuid
  end

  test "a refund made and not recorded is not offered as not made", %{conn: conn} do
    invoice = paid_invoice()

    Req.Test.stub(__MODULE__, fn conn ->
      Repo.update_all(from(i in Invoice, where: i.uuid == ^invoice.uuid),
        set: [paid_amount: Decimal.new("0")]
      )

      Req.Test.json(conn, %{
        "id" => "re_1",
        "amount" => 1000,
        "currency" => "eur",
        "status" => "succeeded",
        "payment_intent" => "pi_123"
      })
    end)

    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{"amount" => "10.00", "payment_method" => "stripe", "description" => "late cancel"}
    render_change(view, "update_refund_form", params)
    render_hook(view, "record_refund", %{})

    assert has_element?(view, "#invoice-refund-pending")
    refute has_element?(view, "#invoice-confirm-no-refund")

    view
    |> form("#invoice-dismiss-unrecorded-refund", %{"checked" => "true"})
    |> render_submit()

    refute has_element?(view, "#invoice-refund-pending")

    assert_activity_logged("billing.unrecorded_refund_dismissed",
      resource_uuid: invoice.uuid,
      metadata_has: %{"amount" => "10.00", "currency" => "EUR", "provider" => "stripe"}
    )
  end

  test "a refund put back after it failed at Stripe is flagged on the invoice page", %{conn: conn} do
    invoice = paid_invoice()
    {:ok, [%{transaction: tx}]} = Billing.refund_at_provider(invoice, %{amount: "10.00"})
    {:ok, _reversal} = Billing.reverse_failed_refund(tx, %{provider: "stripe", status: "failed"})

    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")

    assert has_element?(view, "#invoice-refund-failures")
    assert render(view) =~ "10.00 EUR through Stripe was put back on this invoice"
  end

  test "Already refunded at the provider only records the refund", %{conn: conn} do
    invoice = paid_invoice()
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{
      "amount" => "10.00",
      "payment_method" => "stripe",
      "description" => "refunded in the Stripe dashboard",
      "record_only" => "true"
    }

    render_change(view, "update_refund_form", params)
    refute has_element?(view, "#refund-at-provider-note")
    render_hook(view, "record_refund", %{})

    refute_received {:stripe_refund, _, _}
    assert [row] = refund_rows(invoice)
    assert Decimal.equal?(row.amount, Decimal.new("-10.00"))
    assert row.provider_data["recorded_as_provider_refund"] == true

    # The next opening starts unticked.
    view |> element("button[phx-click=open_refund_modal]") |> render_click()
    assert has_element?(view, "#refund-record-only")
    refute has_element?(view, "#refund-record-only[checked]")
    render_change(view, "update_refund_form", Map.delete(params, "record_only"))
    # The equal refund just recorded is shown first, and nothing is sent.
    render_hook(view, "record_refund", %{})
    refute_received {:stripe_refund, _, _}
    view |> form("#invoice-refund-form", %{"refund_confirmed" => "true"}) |> render_submit()
    assert_received {:stripe_refund, %{"amount" => "1000"}, _}
  end

  test "a record-only refund takes the provider's refund id, and warns without one", %{conn: conn} do
    invoice = paid_invoice()
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    view |> element("button[phx-click=open_refund_modal]") |> render_click()

    params = %{
      "amount" => "10.00",
      "payment_method" => "stripe",
      "description" => "refunded in the Stripe dashboard",
      "record_only" => "true",
      "provider_refund_id" => ""
    }

    render_change(view, "update_refund_form", params)
    assert has_element?(view, "#refund-provider-id-warning")

    render_change(view, "update_refund_form", %{params | "provider_refund_id" => " re_dash_1 "})
    refute has_element?(view, "#refund-provider-id-warning")
    render_hook(view, "record_refund", %{})

    refute_received {:stripe_refund, _, _}
    assert [row] = refund_rows(invoice)
    assert row.provider_transaction_id == "re_dash_1"
    assert row.provider_data["refund_id"] == "re_dash_1"

    # The same id again is refused: it would count the refund twice.
    view |> element("button[phx-click=open_refund_modal]") |> render_click()
    render_change(view, "update_refund_form", %{params | "provider_refund_id" => "re_dash_1"})
    html = render_hook(view, "record_refund", %{})

    assert html =~ "This refund id is already recorded on this invoice."
    assert length(refund_rows(invoice)) == 1
  end

  defp lost_refund(view, amount) do
    view |> element("button[phx-click=open_refund_modal]") |> render_click()
    params = %{"amount" => amount, "payment_method" => "stripe", "description" => "late cancel"}
    render_change(view, "update_refund_form", params)
    render_hook(view, "record_refund", %{})
  end

  test "a refund recorded while the page says nobody knows replaces that message", %{conn: conn} do
    invoice = paid_invoice()
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    lost_refund(view, "10.00")
    assert has_element?(view, "#flash-error")

    {:ok, _} =
      Billing.record_refund(
        Repo.get!(Invoice, invoice.uuid),
        %{amount: "10.00", payment_method: "stripe", description: "from the dashboard"},
        nil
      )

    assert render(view) =~ "The refund of 10.00 EUR is recorded."
    refute has_element?(view, "#flash-error")
    refute has_element?(view, "#invoice-refund-pending")
  end

  test "what the dialog asked about is dropped when the amount changes", %{conn: conn} do
    invoice = paid_invoice()
    {:ok, _} = Billing.refund_at_provider(invoice, %{amount: "10.00"})
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    lost_refund(view, "10.00")
    assert has_element?(view, "#refund-held")

    render_change(view, "update_refund_form", %{"amount" => "5.00"})
    refute has_element?(view, "#refund-held")
  end

  test "the same submit again without the box ticked sends nothing", %{conn: conn} do
    invoice = paid_invoice()
    {:ok, _} = Billing.refund_at_provider(invoice, %{amount: "10.00"})
    assert_received {:stripe_refund, _, _}
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    lost_refund(view, "10.00")
    assert has_element?(view, "#refund-held")
    render_hook(view, "record_refund", %{})

    refute_received {:stripe_refund, _, _}
    assert length(refund_rows(invoice)) == 1
  end

  # 15.00 paid as 5.00 and then 10.00: a refund of all of it goes in two parts.
  defp split_invoice do
    {:ok, invoice} =
      Billing.create_invoice(fixture_user(), %{total: Decimal.new("15.00"), currency: "EUR"})

    {:ok, invoice, _} = Billing.send_invoice(invoice, send_email: false)

    for {amount, intent} <- [{"5.00", "pi_old"}, {"10.00", "pi_123"}] do
      {:ok, _} =
        Billing.record_payment(
          Repo.get!(Invoice, invoice.uuid),
          %{
            amount: amount,
            payment_method: "stripe",
            provider_transaction_id: intent,
            provider_data: %{"payment_intent_id" => intent}
          },
          nil
        )
    end

    Repo.get!(Invoice, invoice.uuid)
  end

  defp part_made(conn) do
    Req.Test.json(conn, %{
      "id" => "re_part",
      "object" => "refund",
      "amount" => 1000,
      "currency" => "eur",
      "status" => "succeeded",
      "payment_intent" => "pi_123"
    })
  end

  test "a repeat that returns only one part of the refund says what remains", %{conn: conn} do
    invoice = split_invoice()
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    lost_refund(view, "15.00")

    Req.Test.stub(__MODULE__, &part_made/1)

    assert render_hook(view, "record_refund", %{}) =~
             "10.00 of 15.00 EUR refunded, 5.00 remain."
  end

  test "an open page does not call a refund recorded when another admin cleared it",
       %{conn: conn} do
    invoice = paid_invoice()
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    lost_refund(view, "10.00")

    # Someone else says it did not go through, then refunds another amount.
    age_pending(invoice)
    current = Repo.get!(Invoice, invoice.uuid)
    %{"key" => key} = Invoice.refund_pending(current)
    {:ok, _, _} = Billing.confirm_no_refund_made(current, key)

    {:ok, _} =
      Billing.record_refund(
        Repo.get!(Invoice, invoice.uuid),
        %{amount: "5.00", payment_method: "stripe", description: "another"},
        nil
      )

    refute render(view) =~ "is recorded."
    refute has_element?(view, "#invoice-refund-pending")
  end

  test "a repeat with no amount that does only a part says what remains", %{conn: conn} do
    invoice = split_invoice()
    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
    lost_refund(view, "")

    Req.Test.stub(__MODULE__, &part_made/1)
    assert render_hook(view, "record_refund", %{}) =~ "5.00 remain to be refunded."
  end

  for event <- ["confirm_no_refund", "dismiss_unrecorded_refund"] do
    test "#{event} is refused once the right to manage invoices is gone", %{conn: conn} do
      invoice = paid_invoice()
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
      {:ok, view, _html} = live(conn, "/en/admin/billing/invoices/#{invoice.uuid}")
      lost_refund(view, "10.00")
      %{"key" => key} = Invoice.refund_pending(Repo.get!(Invoice, invoice.uuid))
      age_pending(invoice)

      # A refund made and not recorded is what the other button is for.
      if unquote(event) == "dismiss_unrecorded_refund" do
        current = Repo.get!(Invoice, invoice.uuid)
        metadata = put_in(current.metadata, ["refund_pending", "state"], "not_recorded")
        current |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
      end

      revoked = fake_scope(roles: ["Employee"], permissions: ["billing"])

      :sys.replace_state(view.pid, fn state ->
        update_in(state.socket.assigns, &Map.put(&1, :phoenix_kit_current_scope, revoked))
      end)

      render_hook(view, unquote(event), %{"key" => key, "checked" => "true"})

      assert has_element?(view, "#flash-error", "permission")
      assert Invoice.refund_pending(Repo.get!(Invoice, invoice.uuid))
    end
  end
end
