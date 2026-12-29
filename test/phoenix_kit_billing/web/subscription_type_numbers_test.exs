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

  # What the field's own box says: its label and its errors.
  defp field_error(html, field) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s|[phx-feedback-for="subscription_type[#{field}]"]|)
    |> LazyHTML.text()
  end

  @too_wide "must be less than or equal to 9999999999999.99"

  for {price, error} <- [
        {"Infinity", "is invalid"},
        {"-Infinity", "is invalid"},
        {"NaN", "is invalid"},
        {"1e1000000", "is invalid"},
        {"99999999999999", @too_wide}
      ] do
    test "a price of #{price} is refused at the field", %{view: view} do
      render_change(view, "validate", params(%{"price" => unquote(price)}))
      html = render_submit(view, "save", params(%{"price" => unquote(price)}))

      assert field_error(html, "price") =~ unquote(error)
      assert Billing.list_subscription_types() == []
    end
  end

  for {order, error} <- [
        {"99999999999999999999", "must be less than or equal to 2147483647"},
        {"2147483648", "must be less than or equal to 2147483647"},
        {"-2147483649", "must be greater than or equal to -2147483648"}
      ] do
    test "a sort order of #{order} is refused at the field", %{view: view} do
      render_change(view, "validate", params(%{"sort_order" => unquote(order)}))
      html = render_submit(view, "save", params(%{"sort_order" => unquote(order)}))

      assert field_error(html, "sort_order") =~ unquote(error)
      assert Billing.list_subscription_types() == []
    end
  end
end
