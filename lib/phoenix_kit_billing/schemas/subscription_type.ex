defmodule PhoenixKitBilling.SubscriptionType do
  @moduledoc """
  Schema for subscription types (pricing tiers).

  Subscription types define the pricing, billing interval, and features
  available at each tier. Types are managed internally and used to
  create subscriptions.

  ## Fields

  - `name` - Display name (e.g., "Basic", "Pro", "Enterprise")
  - `slug` - Unique identifier (e.g., "basic", "pro")
  - `description` - Marketing description
  - `price` - Price per billing period (Decimal), with the tax inside it. A subscription
    keeps the price it started on; see `PhoenixKitBilling.apply_plan_price/1`
  - `currency` - Three-letter currency code (default: "EUR")
  - `interval` - Billing interval: "day", "week", "month", "year"
  - `interval_count` - Number of intervals (e.g., 3 months)
  - `trial_days` - Free trial period in days (default: 0)
  - `features` - List of the features included in this type, as strings (the admin form
    takes one per line). `PhoenixKitBilling.user_has_feature?/2` compares them as
    written
  - `active` - Whether this type is available for new subscriptions
  - `sort_order` - Display order in type listings

  ## Examples

      %SubscriptionType{
        name: "Professional",
        slug: "pro",
        price: Decimal.new("29.99"),
        currency: "EUR",
        interval: "month",
        interval_count: 1,
        trial_days: 14,
        features: ["api_access", "priority_support"],
        active: true
      }
  """

  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  alias PhoenixKit.RepoHelper

  @intervals ~w(day week month year)

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_subscription_types" do
    field(:name, :string)
    field(:slug, :string)
    field(:description, :string)
    field(:price, :decimal)
    field(:currency, :string, default: "EUR")
    field(:interval, :string, default: "month")
    field(:interval_count, :integer, default: 1)
    field(:trial_days, :integer, default: 0)
    field(:features, {:array, :string}, default: [])
    field(:active, :boolean, default: true)
    field(:sort_order, :integer, default: 0)
    field(:metadata, :map, default: %{})

    timestamps(type: :utc_datetime)
  end

  # A date can take it: longer than any period sold, ten years of days.
  @max_interval_count 3650

  @max_trial_days 365

  # The widest the price column holds, `numeric(15, 2)`.
  @max_price Decimal.new("9999999999999.99")

  @doc "The largest `trial_days` a type or a sign-up can be given."
  def max_trial_days, do: @max_trial_days

  @doc "The largest `interval_count` a type can be given."
  def max_interval_count, do: @max_interval_count

  @doc "The billing intervals a type can have."
  def intervals, do: @intervals

  @doc """
  Creates a changeset for a subscription type.

  ## Required fields
  - `name` - Display name
  - `slug` - Unique identifier (URL-friendly)
  - `price` - Price per period

  ## Optional fields
  - `description`, `currency`, `interval`, `interval_count`
  - `trial_days`, `features`, `active`, `sort_order`, `metadata`
  """
  def changeset(type, attrs) do
    type
    |> cast(attrs, [
      :name,
      :slug,
      :description,
      :price,
      :currency,
      :interval,
      :interval_count,
      :trial_days,
      :features,
      :active,
      :sort_order,
      :metadata
    ])
    |> validate_required([:name, :slug, :price])
    |> validate_inclusion(:interval, @intervals)
    |> validate_number(:price,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: @max_price
    )
    |> validate_number(:sort_order,
      greater_than_or_equal_to: -2_147_483_648,
      less_than_or_equal_to: 2_147_483_647
    )
    |> validate_number(:interval_count,
      greater_than: 0,
      less_than_or_equal_to: @max_interval_count
    )
    |> validate_number(:trial_days,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: @max_trial_days
    )
    |> validate_length(:slug, min: 1, max: 50)
    |> validate_format(:currency, ~r/\A[A-Za-z]{3}\z/)
    |> unique_constraint(:slug, name: :phoenix_kit_subscription_types_slug_uidx)
  end

  @doc """
  Returns the billing period in days for this subscription type.
  """
  def billing_period_days(%__MODULE__{interval: interval, interval_count: count}) do
    base_days =
      case interval do
        "day" -> 1
        "week" -> 7
        "month" -> 30
        "year" -> 365
        # Unknown/unvalidated interval — fall back to a monthly cadence.
        _ -> 30
      end

    base_days * count
  end

  @doc """
  Calculates the next billing date from a given start date.
  """
  def next_billing_date(%__MODULE__{interval: interval, interval_count: count}, from_date) do
    case interval do
      "day" ->
        Date.add(from_date, count)

      "week" ->
        Date.add(from_date, count * 7)

      "month" ->
        # Use Elixir's Date.shift for proper month handling
        Date.shift(from_date, month: count)

      "year" ->
        Date.shift(from_date, year: count)

      # Unknown/unvalidated interval — fall back to a monthly cadence.
      _ ->
        Date.shift(from_date, month: count)
    end
  end

  @doc """
  Returns the formatted price string with currency.
  """
  def formatted_price(%__MODULE__{price: price, currency: currency}) do
    "#{Decimal.round(price, 2)} #{currency}"
  end

  @doc """
  Returns the billing interval description (e.g., "monthly", "every 3 months").
  """
  def interval_description(%__MODULE__{interval: interval, interval_count: 1}) do
    case interval do
      "day" -> "daily"
      "week" -> "weekly"
      "month" -> "monthly"
      "year" -> "yearly"
    end
  end

  def interval_description(%__MODULE__{interval: interval, interval_count: count}) do
    "every #{count} #{interval}s"
  end

  @doc """
  Lists all active subscription types ordered by sort_order.
  """
  def list_active do
    import Ecto.Query

    from(t in __MODULE__,
      where: t.active == true,
      order_by: [asc: t.sort_order, asc: t.name]
    )
    |> RepoHelper.repo().all()
  end

  @doc """
  Gets a subscription type by its slug.
  """
  def get_by_slug(slug) do
    RepoHelper.repo().get_by(__MODULE__, slug: slug)
  end
end
