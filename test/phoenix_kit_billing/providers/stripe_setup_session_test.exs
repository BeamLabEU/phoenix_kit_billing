defmodule PhoenixKitBilling.Providers.StripeSetupSessionTest do
  @moduledoc """
  Saving a card through Stripe: `Billing.create_setup_session/3` reaches the
  provider with the user, the session tells the SetupIntent whose card it is, and
  the `setup_intent.succeeded` webhook stores it for that user.

  Exercised against a `Req.Test` stub wired through the `:stripe_req_options`
  application env (a test-only seam, unset in every shipped config).
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{PaymentMethod, Providers, WebhookProcessor}

  setup do
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_fake_not_a_real_key")

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      send(test_pid, {:stripe_request, conn.request_path, params})

      case conn.request_path do
        "/v1/customers" ->
          Req.Test.json(conn, %{"id" => "cus_test_1"})

        "/v1/checkout/sessions" ->
          Req.Test.json(conn, %{"id" => "cs_setup_1", "url" => "https://stripe.test/cs_setup_1"})
      end
    end)

    Application.put_env(:phoenix_kit_billing, :stripe_req_options,
      plug: {Req.Test, __MODULE__},
      retry: false
    )

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
    end)

    :ok
  end

  test "creates a setup session for the user and stores the card the webhook reports" do
    user = fixture_user()

    assert {:ok, %{id: "cs_setup_1", url: "https://stripe.test/cs_setup_1"}} =
             Billing.create_setup_session(user.uuid, :stripe, success_url: "https://shop.test/ok")

    assert_received {:stripe_request, "/v1/customers", %{"email" => email}}
    assert email == user.email

    assert_received {:stripe_request, "/v1/checkout/sessions", params}
    assert params["mode"] == "setup"
    assert params["cancel_url"] == "https://shop.test/ok"
    assert params["setup_intent_data[metadata][user_uuid]"] == to_string(user.uuid)

    payload = %{
      "id" => "evt_#{System.unique_integer([:positive])}",
      "type" => "setup_intent.succeeded",
      "data" => %{
        "object" => %{
          "id" => "seti_1",
          "payment_method" => "pm_card_1",
          "customer" => "cus_test_1",
          "metadata" => %{"user_uuid" => to_string(user.uuid)}
        }
      }
    }

    {:ok, event} = Providers.handle_webhook_event(:stripe, payload)
    assert {:ok, %PaymentMethod{} = pm} = WebhookProcessor.process(event)
    assert pm.user_uuid == user.uuid
    assert pm.provider_payment_method_id == "pm_card_1"
  end

  test "an unknown user is refused before any request" do
    assert {:error, :user_not_found} =
             Billing.create_setup_session(UUIDv7.generate(), :stripe,
               success_url: "https://shop.test/ok"
             )

    refute_received {:stripe_request, _, _}
  end
end
