defmodule PhoenixKitBilling.Web.SettingsGeneralTest do
  @moduledoc """
  Billing → Settings → General: a blank prefix or a due-days value that is not a
  whole number is refused rather than stored, and `get_config/0` reads a blank
  stored value as the default.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  @path "/en/admin/settings/billing"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    Settings.update_setting("billing_invoice_due_days", "14")
    Settings.update_setting("billing_invoice_prefix", "INV")
    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  defp submit(conn, overrides) do
    {:ok, view, _html} = live(conn, @path)

    view
    |> form(
      "form[phx-submit=save_general]",
      Map.merge(
        %{
          "invoice_prefix" => "INV",
          "order_prefix" => "ORD",
          "receipt_prefix" => "RCP",
          "invoice_due_days" => "14",
          "tax_rate" => "0"
        },
        overrides
      )
    )
    |> render_submit()
  end

  test "a cleared due days value is refused and nothing is written", %{conn: conn} do
    html = submit(conn, %{"invoice_due_days" => "", "invoice_prefix" => "NEW"})

    assert html =~ "Invoice due days must be a whole number from 1 to 90"
    refute html =~ "General settings saved"
    assert Settings.get_setting("billing_invoice_due_days") == "14"
    assert Settings.get_setting("billing_invoice_prefix") == "INV"
  end

  test "a blank prefix is refused", %{conn: conn} do
    html = submit(conn, %{"invoice_prefix" => "  "})

    assert html =~ "Number prefixes cannot be blank"
    assert Settings.get_setting("billing_invoice_prefix") == "INV"
  end

  test "valid values are saved trimmed", %{conn: conn} do
    html = submit(conn, %{"invoice_prefix" => " BILL ", "invoice_due_days" => "30"})

    assert html =~ "General settings saved"
    assert Settings.get_setting("billing_invoice_prefix") == "BILL"
    assert Settings.get_setting("billing_invoice_due_days") == "30"
  end

  test "get_config/0 reads blank stored values as the defaults" do
    Settings.update_setting("billing_invoice_due_days", "")
    Settings.update_setting("billing_invoice_prefix", "")

    config = Billing.get_config()

    assert config.invoice_due_days == 14
    assert config.invoice_prefix == "INV"
  end
end
