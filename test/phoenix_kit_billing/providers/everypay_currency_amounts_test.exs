defmodule PhoenixKitBilling.Providers.EveryPayCurrencyAmountsTest do
  @moduledoc """
  §7 (E5) of the per-domain-currency design: `PhoenixKitBilling.Providers.EveryPay`'s
  `decimal_to_amount/1` rounded every outbound amount to exactly two
  decimal places regardless of currency — padding a zero-decimal currency
  harmlessly, but silently dropping a three-decimal currency's third
  digit. `create_checkout_session/2` is the one call site with the
  invoice's own currency on hand (`charge_payment_method/3` and
  `create_refund/3` have none — EveryPay's account fixes the currency
  server-side, and inventing one there would be exactly the guess §7/E5
  forbids), so it now validates/rounds against that currency's real
  `decimal_places` via `MinorUnits`, refusing rather than dropping.

  `ensure_configured/0` (unlike Razorpay's per-request Basic auth) DOES
  run before the currency check, so a fake account is configured below
  purely so these tests reach that check instead of short-circuiting on
  `{:error, :not_configured}` first — same reasoning as the Stripe/PayPal
  suites. No test here exercises a currency EveryPay would actually
  accept, since that requires a real API call this suite cannot stub.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling.Currency
  alias PhoenixKitBilling.Providers.EveryPay

  setup do
    Settings.update_setting("billing_everypay_enabled", "true")
    Settings.update_setting("billing_everypay_api_username", "fake_user")
    Settings.update_setting("billing_everypay_api_secret", "fake_secret")
    Settings.update_setting("billing_everypay_account_name", "EUR3D1")

    Repo.delete_all(Currency)

    {:ok, _eur} =
      PhoenixKitBilling.create_currency(%{
        code: "EUR",
        name: "Euro",
        symbol: "€",
        is_default: true,
        exchange_rate: "1.0"
      })

    {:ok, _jpy} =
      PhoenixKitBilling.create_currency(%{
        code: "JPY",
        name: "Yen",
        symbol: "¥",
        decimal_places: 0,
        exchange_rate: "150.0"
      })

    on_exit(fn ->
      Settings.update_setting("billing_everypay_enabled", "false")
      Settings.update_setting("billing_everypay_api_username", "")
      Settings.update_setting("billing_everypay_api_secret", "")
      Settings.update_setting("billing_everypay_account_name", "")
    end)

    :ok
  end

  describe "create_checkout_session/2" do
    test "refuses an unrecognized invoice currency before any network call" do
      invoice = %{uuid: Ecto.UUID.generate(), total: Decimal.new("10.00"), currency: "XXX"}

      assert {:error, :unknown_currency} =
               EveryPay.create_checkout_session(invoice, success_url: "https://example.com/ok")
    end

    test "refuses a JPY total with a fraction — JPY has zero decimal places" do
      invoice = %{uuid: Ecto.UUID.generate(), total: Decimal.new("10.50"), currency: "JPY"}

      assert {:error, :fractional_amount} =
               EveryPay.create_checkout_session(invoice, success_url: "https://example.com/ok")
    end
  end

  describe "refunded_total/1" do
    setup do
      Application.put_env(:phoenix_kit_billing, :everypay_req_options,
        plug: {Req.Test, __MODULE__}
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_billing, :everypay_req_options) end)
    end

    defp stub_payment(payment) do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, payment) end)
    end

    test "sums the payment's listed refunds in the currency's minor units" do
      stub_payment(%{
        "payment_reference" => "ref_1",
        "currency" => "EUR",
        "refunds" => [%{"amount" => "5.00"}, %{"amount" => "2.50"}]
      })

      assert {:ok, %{amount_refunded_total: 750, currency: "EUR"}} =
               EveryPay.refunded_total("ref_1")
    end

    # The shape of the payment status answer in EveryPay's published API description:
    # no currency and no list of refunds, the two amounts.
    defp published(fields \\ %{}) do
      Map.merge(
        %{
          "payment_reference" => "ref_3",
          "payment_state" => "refunded",
          "initial_amount" => 100.0,
          "standing_amount" => 70.0
        },
        fields
      )
    end

    defp account_currency(code) do
      Settings.update_setting("billing_everypay_account_currency", code)

      on_exit(fn -> Settings.update_setting("billing_everypay_account_currency", "") end)
    end

    defp total(payment) do
      stub_payment(payment)
      EveryPay.refunded_total("ref_3")
    end

    defp total_of(cents), do: {:ok, %{amount_refunded_total: cents, currency: "EUR"}}

    test "without a list, what the payment started with less what still stands" do
      account_currency("EUR")

      assert total(published()) == total_of(3000)
      assert total(published(%{"refunds" => []})) == total_of(3000)
      assert total(published(%{"standing_amount" => 100.0})) == total_of(0)

      assert total(published(%{"initial_amount" => "0.30", "standing_amount" => "0.10"})) ==
               total_of(20)

      assert total(published(%{"initial_amount" => 0.3, "standing_amount" => 0.2})) ==
               total_of(10)
    end

    test "with a list and the amounts, the larger of the two" do
      account_currency("EUR")

      assert total(published(%{"refunds" => [%{"amount" => 45.0}]})) == total_of(4500)
      assert total(published(%{"refunds" => [%{"amount" => 10.0}]})) == total_of(3000)

      # One amount is no pair: the list is all there is.
      listed = published(%{"refunds" => [%{"amount" => 10.0}]}) |> Map.delete("initial_amount")
      assert total(listed) == total_of(1000)
    end

    test "with neither a list nor both amounts it cannot say" do
      account_currency("EUR")

      for payment <- [
            %{"payment_reference" => "ref_3", "currency" => "EUR"},
            %{"payment_reference" => "ref_3", "currency" => "EUR", "refunds" => []},
            Map.delete(published(), "standing_amount"),
            Map.delete(published(), "initial_amount")
          ] do
        assert total(payment) == {:error, :no_refunded_amount}
      end
    end

    test "the currency is the answer's, else the account's, else unknown" do
      assert total(published()) == {:error, :no_currency}

      account_currency("EUR")
      assert total(published()) == total_of(3000)

      # JPY has no minor unit: 30 is 30, in the answer's currency.
      assert total(published(%{"currency" => "JPY"})) ==
               {:ok, %{amount_refunded_total: 30, currency: "JPY"}}
    end

    test "a currency assumed by the caller is used only when there is no other" do
      stub_payment(published())
      assert EveryPay.refunded_total("ref_3", "EUR") == total_of(3000)

      account_currency("JPY")

      assert EveryPay.refunded_total("ref_3", "EUR") ==
               {:ok, %{amount_refunded_total: 30, currency: "JPY"}}

      stub_payment(published(%{"currency" => "EUR"}))
      assert EveryPay.refunded_total("ref_3", "JPY") == total_of(3000)
    end

    test "amounts it cannot read are an error, not zero" do
      account_currency("EUR")

      for fields <- [
            %{"standing_amount" => 100.01},
            %{"standing_amount" => "n/a"},
            %{"initial_amount" => "NaN"},
            %{"initial_amount" => %{}},
            %{"refunds" => [%{"amount" => "five"}]},
            %{"refunds" => [%{}]},
            %{"refunds" => ["5.00"]}
          ] do
        assert total(published(fields)) == {:error, :invalid_amount}, inspect(fields)
      end
    end
  end
end
