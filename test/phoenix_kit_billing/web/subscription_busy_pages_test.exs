defmodule PhoenixKitBilling.Web.SubscriptionBusyPagesTest do
  @moduledoc """
  A button pressed while a charge holds the row: the page stays, says why, and nothing
  is written. A trigger raises the error Postgres raises when the short wait runs out
  (the wait itself is in `subscription_busy_test.exs`, with real locks). And while the
  invoice carries a fresh mark, the pages say a charge is in progress.
  """

  use PhoenixKitBilling.LiveCase

  alias Ecto.Adapters.SQL
  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, Subscription}
  alias PhoenixKitBilling.Test.Repo

  @busy "A charge is in progress: try again in a minute."
  @running "A charge is in progress at the provider"

  setup %{conn: conn} do
    user = fixture_user()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR",
        trial_days: 14
      })

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid})

    ends = DateTime.utc_now() |> DateTime.add(10, :day) |> DateTime.truncate(:second)

    subscription =
      subscription.uuid
      |> then(&Repo.get!(Subscription, &1))
      |> Ecto.Changeset.change(status: "active", trial_end: nil, current_period_end: ends)
      |> Repo.update!()

    %{
      conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid)),
      user: user,
      subscription: subscription
    }
  end

  defp invoice!(context, metadata \\ %{}) do
    {:ok, invoice} =
      Billing.create_invoice(context.user.uuid, %{
        subscription_uuid: context.subscription.uuid,
        status: "sent",
        currency: "EUR",
        subtotal: Decimal.new("5.00"),
        total: Decimal.new("5.00"),
        line_items: [
          %{"name" => "Plan", "quantity" => 1, "unit_price" => "5.00", "total" => "5.00"}
        ],
        metadata: %{"period_end" => DateTime.to_iso8601(context.subscription.current_period_end)}
      })

    # Billing's own keys do not pass `Invoice.changeset/2`.
    invoice
    |> Ecto.Changeset.change(metadata: Map.merge(invoice.metadata, metadata))
    |> Repo.update!()
  end

  defp lock_taken(table) do
    SQL.query!(Repo, """
    CREATE OR REPLACE FUNCTION pkb_test_busy() RETURNS trigger AS $$
    BEGIN RAISE EXCEPTION USING ERRCODE = 'lock_not_available'; END $$ LANGUAGE plpgsql
    """)

    SQL.query!(Repo, """
    CREATE TRIGGER pkb_test_busy BEFORE UPDATE ON #{table}
    FOR EACH ROW EXECUTE FUNCTION pkb_test_busy()
    """)
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/" <> path)
    view
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  describe "a button pressed during a charge" do
    setup %{subscription: subscription} do
      lock_taken("phoenix_kit_subscriptions")
      %{before: stored(subscription)}
    end

    test "Pause and Extend on the edit page", %{conn: conn, subscription: s, before: before} do
      view = open(conn, "subscriptions/#{s.uuid}/edit")

      for event <- ~w(pause_subscription extend_subscription) do
        assert view |> element(~s(button[phx-click="#{event}"])) |> render_click() =~ @busy
      end

      assert stored(s) == before
    end

    test "Cancel on the edit page", %{conn: conn, subscription: s, before: before} do
      view = open(conn, "subscriptions/#{s.uuid}/edit")

      assert render_click(view, "cancel_subscription", %{}) =~ @busy
      assert stored(s) == before
    end

    test "Pause on the detail page", %{conn: conn, subscription: s, before: before} do
      view = open(conn, "subscriptions/#{s.uuid}")

      assert view |> element(~s(button[phx-click="pause"])) |> render_click() =~ @busy
      assert stored(s) == before
    end

    test "Cancel on the list", %{conn: conn, subscription: s, before: before} do
      view = open(conn, "subscriptions")

      assert render_click(view, "cancel_subscription", %{"uuid" => s.uuid}) =~ @busy
      assert stored(s) == before
    end
  end

  test "Record payment and Void on the invoice page", %{conn: conn} = context do
    invoice = invoice!(context)
    view = open(conn, "invoices/#{invoice.uuid}")
    lock_taken("phoenix_kit_invoices")

    render_click(view, "open_payment_modal", %{})
    assert render_submit(view, "record_payment", %{}) =~ @busy
    assert render_submit(view, "void_invoice", %{"reason" => ""}) =~ @busy

    assert Repo.get!(Invoice, invoice.uuid).status == "sent"
  end

  test "Record refund says the invoice is busy", %{conn: conn} = context do
    invoice = invoice!(context)
    attrs = %{amount: Decimal.new("5.00"), payment_method: "bank"}
    {:ok, _payment} = Billing.record_payment(invoice, attrs, nil)

    view = open(conn, "invoices/#{invoice.uuid}")
    lock_taken("phoenix_kit_invoices")

    render_click(view, "open_refund_modal", %{})
    render_change(view, "update_refund_form", %{"amount" => "5", "description" => "returned"})

    assert render_submit(view, "record_refund", %{}) =~ @busy
    assert Decimal.equal?(Repo.get!(Invoice, invoice.uuid).paid_amount, 5)
  end

  test "Pay with provider closes the session it cannot record", %{conn: conn} = context do
    for {key, value} <- [
          {"billing_stripe_enabled", "true"},
          {"billing_stripe_secret_key", "sk_test_123"}
        ],
        do: Settings.update_setting(key, value)

    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:stripe, conn.request_path})

      Req.Test.json(conn, %{
        "id" => "cs_1",
        "url" => "https://stripe.example/cs_1",
        "status" => "expired",
        "expires_at" => System.os_time(:second) + 3600
      })
    end)

    invoice = invoice!(context)
    view = open(conn, "invoices/#{invoice.uuid}")
    Req.Test.allow(__MODULE__, self(), view.pid)
    lock_taken("phoenix_kit_invoices")

    assert render_click(view, "pay_with_provider", %{"provider" => "stripe"}) =~ @busy
    assert_received {:stripe, "/v1/checkout/sessions"}
    assert_received {:stripe, "/v1/checkout/sessions/cs_1/expire"}
  end

  test "a paid invoice shows no charge in progress", context do
    mark = %{
      "id" => "f1",
      "provider" => "everypay",
      "reason" => ":charge_started",
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    invoice = invoice!(context, %{"payment_uncertain" => mark})
    invoice |> Ecto.Changeset.change(status: "paid") |> Repo.update!()

    refute context.conn |> open("invoices/#{invoice.uuid}") |> render() =~ @running
  end

  describe "a fresh mark" do
    setup context do
      mark = %{
        "id" => "f1",
        "provider" => "everypay",
        "reason" => ":charge_started",
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      %{invoice: invoice!(context, %{"payment_uncertain" => mark}), mark: mark}
    end

    test "is shown as a charge in progress, with nothing to clear", context do
      for {path, form} <- [
            {"invoices/#{context.invoice.uuid}", "#invoice-confirm-no-payment"},
            {"subscriptions/#{context.subscription.uuid}", "#subscription-confirm-no-payment"}
          ] do
        view = open(context.conn, path)

        assert render(view) =~ @running
        refute has_element?(view, form)
      end
    end

    test "that nobody finished can be cleared", %{invoice: invoice, mark: mark} = context do
      old = %{mark | "at" => "2020-01-01T00:00:00Z"}

      invoice
      |> Ecto.Changeset.change(metadata: Map.put(invoice.metadata, "payment_uncertain", old))
      |> Repo.update!()

      view = open(context.conn, "invoices/#{invoice.uuid}")

      refute render(view) =~ @running
      assert has_element?(view, "#invoice-confirm-no-payment")
    end
  end
end
