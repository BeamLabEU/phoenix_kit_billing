defmodule PhoenixKitBilling.Web.SubscriptionFormUncertainChargeTest do
  @moduledoc """
  A first charge that may have taken the money leaves a subscription behind. The new
  subscription form must not stay open on it: a second click on Create would make
  another subscription and charge the card again.
  """

  use PhoenixKitBilling.LiveCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{PaymentMethod, Subscription}
  alias PhoenixKitBilling.Test.Repo

  setup %{conn: conn} do
    start_supervised!({Oban, repo: Repo, testing: :manual})

    for {key, value} <- [
          {"billing_enabled", "true"},
          {"billing_everypay_enabled", "true"},
          {"billing_everypay_api_username", "u"},
          {"billing_everypay_api_secret", "s"},
          {"billing_everypay_account_name", "EUR3D1"}
        ],
        do: Settings.update_setting(key, value)

    Application.put_env(:phoenix_kit_billing, :everypay_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :everypay_req_options)
      Settings.update_setting("billing_everypay_enabled", "false")
    end)

    user = fixture_user()
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    method =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: "everypay",
        provider_payment_method_id: "tok_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert!()

    {:ok, conn: conn, user: user, type: type, method: method}
  end

  defp create(%{conn: conn, user: user, type: type, method: method}, answer) do
    Req.Test.stub(__MODULE__, answer)
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/new")
    Req.Test.allow(__MODULE__, self(), view.pid)

    render_hook(view, "select_user", %{"id" => user.uuid})
    render_hook(view, "select_subscription_type", %{"subscription_type_uuid" => type.uuid})
    render_hook(view, "toggle_trial", %{"enable" => "false"})
    render_hook(view, "select_payment_method", %{"payment_method_uuid" => method.uuid})

    capture_log(fn -> render_hook(view, "save", %{}) end)

    assert [%Subscription{status: "past_due"} = subscription] =
             Repo.all(from(s in Subscription, where: s.user_uuid == ^user.uuid))

    {view, subscription}
  end

  test "a charge that timed out leads to the subscription it left", context do
    {view, subscription} = create(context, &Req.Test.transport_error(&1, :timeout))

    assert_redirect(view, "/admin/billing/subscriptions/#{subscription.uuid}")
  end

  test "a charge taken in another currency leads to the subscription it left", context do
    {view, subscription} =
      create(
        context,
        &Req.Test.json(&1, %{
          "payment_state" => "settled",
          "payment_reference" => "ep_usd",
          "currency" => "USD"
        })
      )

    assert_redirect(view, "/admin/billing/subscriptions/#{subscription.uuid}")
  end

  test "a charge in doubt that cannot be noted leads there too", context do
    Repo.query!("""
    CREATE FUNCTION pkb_test_no_note() RETURNS trigger AS $$
    BEGIN
      IF NEW.metadata->'payment_uncertain'->>'reason' <> ':charge_started' THEN
        RAISE EXCEPTION 'no note';
      END IF;
      RETURN NEW;
    END $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER pkb_test_no_note BEFORE UPDATE ON phoenix_kit_invoices
    FOR EACH ROW EXECUTE FUNCTION pkb_test_no_note()
    """)

    {view, subscription} =
      create(context, &Req.Test.json(&1, %{"payment_state" => "waiting_for_3ds_response"}))

    assert_redirect(view, "/admin/billing/subscriptions/#{subscription.uuid}")
  end
end
