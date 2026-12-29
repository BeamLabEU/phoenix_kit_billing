defmodule PhoenixKitBilling.Web.ProviderSettingsSaveTest do
  @moduledoc """
  Billing → Settings → Providers: the credential inputs never carry the stored
  value, so a blank field on save keeps what is stored.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings

  @path "/en/admin/settings/billing/providers"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  test "saving one Stripe field keeps the other stored credentials", %{conn: conn} do
    Settings.update_setting("billing_stripe_secret_key", "sk_test_kept")
    Settings.update_setting("billing_stripe_publishable_key", "pk_test_kept")
    Settings.update_setting("billing_stripe_webhook_secret", "whsec_old")

    {:ok, view, _html} = live(conn, @path)

    html =
      view
      |> form("form[phx-submit=save_stripe]", %{
        "secret_key" => "",
        "publishable_key" => "",
        "webhook_secret" => "whsec_new"
      })
      |> render_submit()

    assert html =~ "Stripe settings saved"
    assert Settings.get_setting("billing_stripe_secret_key") == "sk_test_kept"
    assert Settings.get_setting("billing_stripe_publishable_key") == "pk_test_kept"
    assert Settings.get_setting("billing_stripe_webhook_secret") == "whsec_new"
  end

  test "saving EveryPay with blank credentials still writes the mode", %{conn: conn} do
    Settings.update_setting("billing_everypay_api_username", "user_kept")
    Settings.update_setting("billing_everypay_mode", "test")

    {:ok, view, _html} = live(conn, @path)

    view
    |> form("form[phx-submit=save_everypay]", %{
      "mode" => "live",
      "api_username" => "",
      "api_secret" => "",
      "account_name" => ""
    })
    |> render_submit()

    assert Settings.get_setting("billing_everypay_api_username") == "user_kept"
    assert Settings.get_setting("billing_everypay_mode") == "live"
  end

  # Since PayPal lost its pay button the card must not read like a checkout option.
  test "the PayPal card says it has no pay button", %{conn: conn} do
    {:ok, view, _html} = live(conn, @path)

    assert view |> element("#paypal-no-pay-button") |> render() =~ "no pay button"
  end

  # A blank field keeps the stored value, so before this nothing in the UI could take
  # a credential out of the database (disabling left it stored).
  test "Clear credentials deletes the provider's credentials and switches it off", %{
    conn: conn
  } do
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_gone")
    Settings.update_setting("billing_stripe_webhook_secret", "whsec_gone")
    Settings.update_setting("billing_paypal_client_id", "paypal_kept")
    on_exit(fn -> Settings.update_setting("billing_paypal_client_id", "") end)

    {:ok, view, _html} = live(conn, @path)

    html = view |> element("#clear-stripe-credentials") |> render_click()

    assert html =~ "Credentials deleted"
    assert Settings.get_setting("billing_stripe_enabled") == "false"
    assert Settings.get_setting("billing_stripe_secret_key", "") == ""
    assert Settings.get_setting("billing_stripe_webhook_secret", "") == ""
    assert Settings.get_setting("billing_paypal_client_id") == "paypal_kept"
  end

  # Left behind, it would refuse the invoices of the next account entered.
  test "clearing EveryPay forgets its account currency", %{conn: conn} do
    Settings.update_setting("billing_everypay_account_currency", "USD")
    on_exit(fn -> Settings.delete_setting("billing_everypay_account_currency") end)

    {:ok, view, _html} = live(conn, @path)
    view |> element("#clear-everypay-credentials") |> render_click()

    assert Settings.get_setting("billing_everypay_account_currency", "") == ""
  end
end
