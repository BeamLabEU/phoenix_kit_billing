defmodule PhoenixKitBilling.Providers.RazorpayEventIdTest do
  @moduledoc """
  The key a Razorpay event is deduplicated by. Razorpay's body has no event id
  (it is the `x-razorpay-event-id` header, which the controller copies in), so
  an entity id alone gave payment.authorized and payment.captured for one
  payment the same key and the second was dropped as a duplicate.
  """

  use ExUnit.Case, async: true

  alias PhoenixKitBilling.Providers.Razorpay

  defp payment_event(event, extra \\ %{}) do
    Map.merge(
      %{
        "event" => event,
        "payload" => %{
          "payment" => %{
            "entity" => %{
              "id" => "pay_1",
              "order_id" => "order_1",
              "amount" => 1000,
              "currency" => "INR",
              "notes" => %{}
            }
          }
        }
      },
      extra
    )
  end

  test "two events about one payment get different keys" do
    {:ok, authorized} = Razorpay.handle_webhook_event(payment_event("payment.authorized"))
    {:ok, captured} = Razorpay.handle_webhook_event(payment_event("payment.captured"))

    assert authorized.event_id != captured.event_id
    assert captured.event_id == "payment.captured:pay_1"
  end

  test "the event id from the header wins" do
    {:ok, captured} =
      Razorpay.handle_webhook_event(payment_event("payment.captured", %{"event_id" => "evt_1"}))

    assert captured.event_id == "evt_1"
  end
end
