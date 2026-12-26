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
end
