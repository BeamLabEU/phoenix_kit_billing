defmodule PhoenixKitBilling.TaxRateSettingTest do
  @moduledoc """
  The `billing_default_tax_rate` setting: what subscriptions and checkout charge for
  each way it can be stored.

  A rate typed with a decimal comma lost its fraction, one outside 0-100 was applied
  as it stood, and text after a number was ignored.
  """

  use PhoenixKitBilling.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitBilling.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, PaymentMethod}

  @rate "billing_default_tax_rate"

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual})
    Settings.update_setting("billing_stripe_enabled", "true")
    Settings.update_setting("billing_stripe_secret_key", "sk_test_123")
    Settings.update_setting("billing_tax_enabled", "true")
    Application.put_env(:phoenix_kit_billing, :stripe_req_options, plug: {Req.Test, __MODULE__})

    Req.Test.stub(__MODULE__, fn conn ->
      id = System.unique_integer([:positive])

      Req.Test.json(conn, %{
        "id" => "pi_#{id}",
        "status" => "succeeded",
        "latest_charge" => "ch_#{id}"
      })
    end)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_billing, :stripe_req_options)
      Settings.update_setting("billing_stripe_enabled", "false")
      Settings.update_setting("billing_stripe_secret_key", "")
      Settings.update_setting("billing_tax_enabled", "false")
      Settings.update_setting(@rate, "0")
    end)

    :ok
  end

  # Signs a new customer up to a 12.40 plan and returns the invoice charged for it.
  defp invoice_of_a_sign_up do
    user = fixture_user()

    method =
      %PaymentMethod{}
      |> PaymentMethod.changeset(%{
        provider: "stripe",
        provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
        provider_customer_id: "cus_1",
        user_uuid: user.uuid,
        status: "active"
      })
      |> Repo.insert!()

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("12.40"),
        currency: "EUR"
      })

    {:ok, _subscription} =
      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        payment_method_uuid: method.uuid
      })

    Repo.one!(from(i in Invoice, where: i.user_uuid == ^user.uuid))
  end

  defp assert_charges(rate, percent, net, tax) do
    assert Decimal.equal?(Billing.get_tax_rate(), rate)
    assert Decimal.equal?(Billing.tax_rate_for(nil), rate)
    assert Billing.get_tax_rate_percent() == percent

    invoice = invoice_of_a_sign_up()

    assert Decimal.equal?(invoice.subtotal, net)
    assert Decimal.equal?(invoice.tax_amount, tax)
    assert Decimal.equal?(invoice.total, "12.40")
  end

  # These pass on the code before this change too: nothing moves for a rate that
  # was stored properly.
  describe "a rate stored properly charges what it did" do
    test "none stored at all" do
      assert_charges("0", 0, "12.40", "0")
    end

    for {stored, rate, percent, net, tax} <- [
          {"", "0", 0, "12.40", "0"},
          {"0", "0", 0, "12.40", "0"},
          {"24", "0.24", 24, "10.00", "2.40"},
          {"24.5", "0.245", 24, "9.96", "2.44"},
          {"20%", "0.20", 20, "10.33", "2.07"}
        ] do
      test "stored as #{inspect(stored)}" do
        Settings.update_setting(@rate, unquote(stored))

        assert_charges(unquote(rate), unquote(percent), unquote(net), unquote(tax))
      end
    end
  end

  describe "these charge differently than before" do
    for {stored, before, rate, percent, net, tax} <- [
          {"24,5", "24%", "0.245", 24, "9.96", "2.44"},
          {" 24", "none", "0.24", 24, "10.00", "2.40"},
          {"-5", "-5%", "0", 0, "12.40", "0"},
          {"200", "200%", "0", 0, "12.40", "0"},
          {"24abc", "24%", "0", 0, "12.40", "0"},
          {"1e1", "10%", "0", 0, "12.40", "0"},
          {"NaN", "not a number", "0", 0, "12.40", "0"},
          {"Infinity", "not a number", "0", 0, "12.40", "0"}
        ] do
      test "#{inspect(stored)}, which was #{before}" do
        Settings.update_setting(@rate, unquote(stored))

        capture_log(fn ->
          assert_charges(unquote(rate), unquote(percent), unquote(net), unquote(tax))
        end)
      end
    end
  end

  test "an unreadable rate is logged once for each invoice made" do
    Settings.update_setting(@rate, "abc")

    log = capture_log(fn -> invoice_of_a_sign_up() end)

    assert [_, _] = String.split(log, "billing_default_tax_rate")
  end
end
