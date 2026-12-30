defmodule PhoenixKitBilling.Subscription do
  @moduledoc """
  Schema for subscriptions (master record).

  Subscriptions are controlled internally by PhoenixKit, NOT by payment providers.
  This allows using any payment provider (even those without subscription APIs)
  and provides full control over subscription lifecycle.

  ## Status Lifecycle

  ```
  trialing -> active -> [past_due -> active] -> cancelled
                     -> paused -> active
                     -> cancelled
  ```

  - `trialing` - Free trial period active
  - `active` - Subscription is active and paid
  - `past_due` - Payment failed, in grace period
  - `paused` - Subscription temporarily paused by user
  - `cancelled` - Subscription ended

  ## Paying

  A subscription pays in advance: a plan with no trial at signup, a trial when it ends
  (a trial's period is the trial), and then at the end of each period for the next one.

  It pays `price`, in `currency`: a snapshot of the plan, with the tax inside it. An
  edit of the plan changes neither; see `PhoenixKitBilling.change_subscription_type/3`
  and `PhoenixKitBilling.apply_plan_price/1`.

  ## Renewal Process

  Renewals are handled by Oban workers:
  1. `SubscriptionRenewalWorker` runs daily, checks subscriptions near period end, and
     trials that are over
  2. Creates invoice for the subscription
  3. Charges saved payment method via provider
  4. On success: extends `current_period_end`
  5. On failure: sets status to `past_due`, increments `renewal_attempts`

  ## Grace Period (Dunning)

  When payment fails:
  1. Status changes to `past_due`
  2. `grace_period_end` is set (configurable days)
  3. `SubscriptionDunningWorker` retries payment
  4. After max attempts or grace period end: subscription cancelled
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitBilling.{BillingProfile, PaymentMethod, SubscriptionType}

  @type t :: %__MODULE__{}

  @statuses ~w(trialing active past_due paused cancelled)

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_subscriptions" do
    # Plan snapshot: what the subscription pays, whatever the plan costs now
    field(:plan_name, :string)
    field(:price, :decimal)
    field(:currency, :string, default: "EUR")

    # Provider
    field(:provider, :string)
    field(:provider_subscription_id, :string)

    field(:status, :string, default: "active")

    # Billing period
    field(:current_period_start, :utc_datetime)
    field(:current_period_end, :utc_datetime)

    # Cancellation
    field(:cancel_at_period_end, :boolean, default: false)
    field(:cancelled_at, :utc_datetime)

    # Trial
    field(:trial_start, :utc_datetime)
    field(:trial_end, :utc_datetime)

    # Dunning (failed payment handling)
    field(:grace_period_end, :utc_datetime)
    field(:renewal_attempts, :integer, default: 0)
    field(:last_renewal_attempt_at, :utc_datetime)
    field(:last_renewal_error, :string)

    # Metadata
    field(:metadata, :map, default: %{})

    # Associations
    belongs_to(:user, PhoenixKit.Users.Auth.User,
      foreign_key: :user_uuid,
      references: :uuid,
      type: UUIDv7,
      define_field: false
    )

    field(:user_uuid, UUIDv7)

    belongs_to(:billing_profile, BillingProfile,
      foreign_key: :billing_profile_uuid,
      references: :uuid,
      type: UUIDv7
    )

    belongs_to(:subscription_type, SubscriptionType,
      foreign_key: :subscription_type_uuid,
      references: :uuid,
      type: UUIDv7
    )

    belongs_to(:payment_method, PaymentMethod,
      foreign_key: :payment_method_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end

  @doc """
  Creates a changeset for creating a new subscription.
  """
  def changeset(subscription, attrs) do
    subscription
    |> cast(attrs, [
      :plan_name,
      :price,
      :currency,
      :provider,
      :provider_subscription_id,
      :status,
      :current_period_start,
      :current_period_end,
      :cancel_at_period_end,
      :cancelled_at,
      :trial_start,
      :trial_end,
      :grace_period_end,
      :renewal_attempts,
      :last_renewal_attempt_at,
      :last_renewal_error,
      :metadata,
      :user_uuid,
      :billing_profile_uuid,
      :subscription_type_uuid,
      :payment_method_uuid
    ])
    |> validate_required([
      :plan_name,
      :price,
      :currency,
      :user_uuid,
      :subscription_type_uuid,
      :current_period_start,
      :current_period_end
    ])
    |> validate_inclusion(:status, @statuses)
    |> foreign_key_constraint(:user_uuid)
    |> foreign_key_constraint(:billing_profile_uuid)
    |> foreign_key_constraint(:subscription_type_uuid)
    |> foreign_key_constraint(:payment_method_uuid)
  end

  @doc """
  Changeset for activating a subscription after successful payment. The new period
  starts where the old one ended.
  """
  def activate_changeset(subscription, period_end) do
    subscription
    |> change(%{
      status: "active",
      current_period_start: subscription.current_period_end,
      current_period_end: period_end,
      renewal_attempts: 0,
      grace_period_end: nil
    })
  end

  @doc """
  Changeset for marking subscription as past_due.
  """
  def past_due_changeset(subscription, grace_period_end) do
    subscription
    |> change(%{
      status: "past_due",
      grace_period_end: grace_period_end,
      renewal_attempts: subscription.renewal_attempts + 1,
      last_renewal_attempt_at: UtilsDate.utc_now()
    })
  end

  @doc """
  Changeset for pausing a subscription.
  """
  def pause_changeset(subscription) do
    subscription
    |> change(%{status: "paused"})
  end

  @doc """
  Changeset for resuming a subscription: a paused one becomes active, and a pending
  cancellation is taken back. A trial stays a trial.
  """
  def resume_changeset(%__MODULE__{status: "paused"} = subscription) do
    change(subscription, %{status: "active", cancel_at_period_end: false})
  end

  def resume_changeset(subscription) do
    change(subscription, %{cancel_at_period_end: false})
  end

  @doc """
  Changeset for cancelling a subscription.
  """
  def cancel_changeset(subscription, immediately \\ false) do
    if immediately do
      subscription
      |> change(%{
        status: "cancelled",
        cancelled_at: UtilsDate.utc_now()
      })
    else
      subscription
      |> change(%{
        cancel_at_period_end: true
      })
    end
  end

  @doc """
  Changeset for starting a trial.
  """
  def trial_changeset(subscription, trial_end) do
    subscription
    |> change(%{
      status: "trialing",
      trial_start: UtilsDate.utc_now(),
      trial_end: trial_end
    })
  end

  # ============================================
  # Status Helpers
  # ============================================

  @doc """
  Returns true if the subscription has not ended and is not paused: its status is
  `active`, `trialing` or `past_due`, whatever its dates say.

  This is not whether the customer has the service now: a `past_due` subscription stays
  active here after its grace period, until dunning ends it. For that, ask
  `in_service?/2`.
  """
  def active?(%__MODULE__{status: status}) when status in ["active", "trialing", "past_due"] do
    true
  end

  def active?(_), do: false

  @doc """
  Returns true if the customer has the service of this subscription at `now`.

  - `active` and `trialing` - yes, also past the end of the period or the trial. The
    daily run takes a trial only once it is over, so up to a day passes before it is
    charged, and either answer covers that day: paid, the next period starts where this
    one ended; not paid, the grace period starts. The same goes for a period of no
    length, which a first charge still running or a pause resumed after its period
    leaves for the run to charge. Nothing here watches the run itself: a host where it
    does not run keeps these in service.
  - `active`, `trialing` or `past_due`, and set to cancel at the period's end - until
    `current_period_end`, and no longer, also when the daily run has not ended it yet.
  - `past_due` - until `grace_period_end`, and never less than the period already paid
    for: a renewal is charged up to a day before the period ends. With no
    `grace_period_end`, until the period's end.
  - `paused` and `cancelled` - no, whatever is left of the period.

  An end is not part of the time it ends: at that very moment the answer is no.

  `active?/1` looks at the status only.

  ## Examples

      Subscription.in_service?(subscription)
      Subscription.in_service?(subscription, ~U[2026-01-31 12:00:00Z])
  """
  @spec in_service?(t(), DateTime.t()) :: boolean()
  def in_service?(subscription, now \\ UtilsDate.utc_now())

  def in_service?(%__MODULE__{status: status, cancel_at_period_end: true} = subscription, now)
      when status in ["active", "trialing", "past_due"],
      do: before?(now, subscription.current_period_end)

  def in_service?(%__MODULE__{status: status}, _now) when status in ["active", "trialing"],
    do: true

  def in_service?(%__MODULE__{status: "past_due"} = subscription, now) do
    before?(now, subscription.grace_period_end) or before?(now, subscription.current_period_end)
  end

  def in_service?(%__MODULE__{}, _now), do: false

  defp before?(_now, nil), do: false
  defp before?(now, ends), do: DateTime.compare(now, ends) == :lt

  @doc """
  Returns true if the subscription is in trial period.
  """
  def trialing?(%__MODULE__{status: "trialing"}), do: true
  def trialing?(_), do: false

  @doc """
  Returns true if the subscription is past due (payment failed).
  """
  def past_due?(%__MODULE__{status: "past_due"}), do: true
  def past_due?(_), do: false

  @doc """
  Returns true if the subscription is cancelled.
  """
  def cancelled?(%__MODULE__{status: "cancelled"}), do: true
  def cancelled?(_), do: false

  @doc """
  Returns true if the subscription is paused.
  """
  def paused?(%__MODULE__{status: "paused"}), do: true
  def paused?(_), do: false

  @doc """
  Returns true if the subscription can be paused: it is running and in good standing.
  A past due one is left to dunning, which a pause would switch off.
  """
  def pausable?(%__MODULE__{status: status}), do: status in ["active", "trialing"]

  @doc """
  Returns true if there is something to resume: a pause, or a pending cancellation.
  A cancelled subscription never comes back without a payment.
  """
  def resumable?(%__MODULE__{status: "paused"}), do: true

  def resumable?(%__MODULE__{status: status, cancel_at_period_end: true})
      when status in ["active", "trialing"],
      do: true

  def resumable?(_), do: false

  @doc """
  Returns true if the subscription will be cancelled at period end.
  """
  def cancelling?(%__MODULE__{cancel_at_period_end: true}), do: true
  def cancelling?(_), do: false

  @doc """
  Returns true if renewal is due (period end is near or past).
  """
  def renewal_due?(%__MODULE__{current_period_end: period_end}) when not is_nil(period_end) do
    DateTime.compare(period_end, UtilsDate.utc_now()) != :gt
  end

  def renewal_due?(_), do: false

  @doc """
  Returns true if we should attempt renewal (within 24 hours of period end).
  """
  def should_renew?(%__MODULE__{current_period_end: period_end, status: status})
      when status in ["active", "trialing"] and not is_nil(period_end) do
    hours_until_end = DateTime.diff(period_end, UtilsDate.utc_now(), :hour)
    hours_until_end <= 24
  end

  def should_renew?(_), do: false

  @doc """
  Returns true if grace period has expired.
  """
  def grace_period_expired?(%__MODULE__{grace_period_end: nil}), do: false

  def grace_period_expired?(%__MODULE__{grace_period_end: grace_end}) do
    DateTime.compare(grace_end, UtilsDate.utc_now()) != :gt
  end

  @doc """
  Returns the number of days remaining in the current period.
  """
  def days_remaining(%__MODULE__{current_period_end: nil}), do: 0

  def days_remaining(%__MODULE__{current_period_end: period_end}) do
    case DateTime.diff(period_end, UtilsDate.utc_now(), :day) do
      days when days > 0 -> days
      _ -> 0
    end
  end
end
