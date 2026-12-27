defmodule PhoenixKitBilling.Providers.PayPalHostedCheckoutTest do
  @moduledoc """
  PayPal's hosted checkout is not finished: an approved order is never captured and
  its webhooks cannot be verified, so a buyer could approve and pay nothing, or an
  invoice could be booked from an APPROVED event with no amount. It is not offered:
  no pay button, and a checkout session for it is refused before any network call.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling.Providers

  setup do
    for {key, value} <- [
          {"billing_paypal_enabled", "true"},
          {"billing_paypal_client_id", "client"},
          {"billing_paypal_client_secret", "secret"}
        ],
        do: Settings.update_setting(key, value)

    on_exit(fn ->
      Settings.update_setting("billing_paypal_enabled", "false")
      Settings.update_setting("billing_paypal_client_id", "")
      Settings.update_setting("billing_paypal_client_secret", "")
    end)

    :ok
  end

  test "an available PayPal gets no pay button" do
    assert :paypal in Providers.list_available_providers()
    refute :paypal in Providers.list_checkout_providers()
  end

  test "a checkout session for PayPal is refused" do
    assert {:error, :not_supported} = Providers.create_checkout_session(:paypal, %{}, [])
    assert {:error, :not_supported} = Providers.create_checkout_session("paypal", %{}, [])
  end
end
