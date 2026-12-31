defmodule PhoenixKitBilling.Web.Components.SubscriptionHelpers do
  @moduledoc """
  Shared helper functions for subscription-related LiveViews.

  Provides formatting and display utilities used across subscription list,
  detail, form, and subscription type pages.
  """

  use Gettext, backend: PhoenixKitBilling.Gettext

  @doc """
  The name a subscription goes by in the header trail: its type's name.
  A subscription has no number of its own.
  """
  def subscription_name(%{subscription_type: %{name: name}}) when is_binary(name), do: name
  def subscription_name(_subscription), do: gettext("Subscription")

  @doc """
  What the activity log keeps about a plan change: the plan and the price before
  and after.
  """
  def plan_change_metadata(previous, changed) do
    %{
      "previous_subscription_type_uuid" => previous.subscription_type_uuid,
      "previous_price" => to_string(previous.price),
      "previous_currency" => previous.currency,
      "subscription_type_uuid" => changed.subscription_type_uuid,
      "price" => to_string(changed.price),
      "currency" => changed.currency
    }
  end

  @doc """
  The text for a refused plan change. `:period_invoice_open` means something else
  here than on Resume, and says what to do with the invoice.
  """
  def plan_change_error(:period_invoice_open) do
    gettext(
      "The invoice of the current period does not record its billing length, so only a type with the same billing interval can be chosen. To choose another, void that invoice, or record its payment and wait for the next period to start."
    )
  end

  def plan_change_error(reason), do: PhoenixKitBilling.Errors.message(reason)

  @doc """
  The type with `uuid` as the page lists it, to hand to
  `PhoenixKitBilling.change_subscription_type/3` as `:offered`. A type that is not on
  the list was never shown with its terms, so it is refused.
  """
  def offered_type(_types, uuid) when uuid in [nil, ""],
    do: {:error, :subscription_type_not_found}

  def offered_type(types, uuid) do
    case Enum.find(types, &(to_string(&1.uuid) == to_string(uuid))) do
      nil -> {:error, :subscription_type_inactive}
      type -> {:ok, type}
    end
  end

  @doc """
  Returns the daisyUI badge class for a subscription status.
  """
  def status_badge_class(status) do
    case status do
      "active" -> "badge-success"
      "trialing" -> "badge-info"
      "past_due" -> "badge-warning"
      "paused" -> "badge-neutral"
      "cancelled" -> "badge-error"
      _ -> "badge-ghost"
    end
  end

  @doc """
  The name of a subscription status in the reader's language. Core's `status_badge`
  would otherwise derive an English one from the stored value.
  """
  @spec status_label(String.t()) :: String.t()
  def status_label("active"), do: pgettext("subscription status", "Active")
  def status_label("trialing"), do: pgettext("subscription status", "Trialing")
  def status_label("past_due"), do: pgettext("subscription status", "Past due")
  def status_label("paused"), do: pgettext("subscription status", "Paused")
  def status_label("cancelled"), do: pgettext("subscription status", "Cancelled")
  def status_label(status), do: status |> String.replace("_", " ") |> String.capitalize()

  @doc """
  Formats a billing interval into a human-readable string.
  """
  def format_interval(nil, _), do: "-"
  def format_interval(_, nil), do: "-"

  def format_interval(interval, interval_count) do
    case {interval, interval_count} do
      {"month", 1} -> gettext("Monthly")
      {"month", n} -> ngettext("Every %{count} months", "Every %{count} months", n, count: n)
      {"year", 1} -> gettext("Yearly")
      {"year", n} -> ngettext("Every %{count} years", "Every %{count} years", n, count: n)
      {"week", 1} -> gettext("Weekly")
      {"week", n} -> ngettext("Every %{count} weeks", "Every %{count} weeks", n, count: n)
      {"day", 1} -> gettext("Daily")
      {"day", n} -> ngettext("Every %{count} days", "Every %{count} days", n, count: n)
      _ -> "#{interval_count} #{interval}(s)"
    end
  end

  @doc """
  The confirmation the Resume button asks for: nil for a resume that keeps the
  period, and for one that starts a new period today (it ended while paused), what
  the customer will be charged and when they are next billed.
  """
  @spec resume_confirmation(PhoenixKitBilling.Subscription.t()) :: String.t() | nil
  def resume_confirmation(%PhoenixKitBilling.Subscription{} = subscription) do
    if PhoenixKitBilling.resume_starts_new_period?(subscription) do
      gettext(
        "Its period ended on %{ended} while it was paused. Resuming starts a new period today: the customer is charged %{amount} %{currency} (one full period) at the next daily run, and is next billed on %{next}. The unused days before the pause are not credited.",
        ended: Date.to_iso8601(DateTime.to_date(subscription.current_period_end)),
        amount: subscription.price && Decimal.to_string(subscription.price, :normal),
        currency: subscription.currency,
        next: next_billing_after_resume(subscription)
      )
    end
  end

  defp next_billing_after_resume(%{
         subscription_type: %PhoenixKitBilling.SubscriptionType{} = plan
       }) do
    plan
    |> PhoenixKitBilling.SubscriptionType.next_billing_date(Date.utc_today())
    |> Date.to_iso8601()
  end

  defp next_billing_after_resume(_subscription), do: "-"
end
