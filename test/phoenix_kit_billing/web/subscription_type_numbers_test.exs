defmodule PhoenixKitBilling.Web.SubscriptionTypeNumbersTest do
  @moduledoc """
  Numbers the subscription type form takes from the browser and the database cannot
  hold: the form says so instead of crashing.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")

    {:ok, view, _html} =
      live(put_test_scope(conn, fake_scope()), "/en/admin/billing/subscription-types/new")

    %{view: view}
  end

  defp params(overrides) do
    %{
      "subscription_type" =>
        Map.merge(
          %{
            "name" => "Plan",
            "slug" => "plan-#{System.unique_integer([:positive])}",
            "price" => "5.00",
            "interval" => "month",
            "interval_count" => "1"
          },
          overrides
        )
    }
  end

  for price <- ["Infinity", "-Infinity", "NaN", "1e1000000", "99999999999999"] do
    test "a price of #{price} is refused at the field", %{view: view} do
      render_change(view, "validate", params(%{"price" => unquote(price)}))
      html = render_submit(view, "save", params(%{"price" => unquote(price)}))

      assert html =~ "Price"
      assert Billing.list_subscription_types() == []
    end
  end

  for order <- ["99999999999999999999", "2147483648", "-2147483649"] do
    test "a sort order of #{order} is refused at the field", %{view: view} do
      render_change(view, "validate", params(%{"sort_order" => unquote(order)}))
      render_submit(view, "save", params(%{"sort_order" => unquote(order)}))

      assert Billing.list_subscription_types() == []
    end
  end
end
