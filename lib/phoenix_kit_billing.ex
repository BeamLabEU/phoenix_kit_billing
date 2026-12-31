defmodule PhoenixKitBilling do
  @moduledoc """
  Main context for PhoenixKit Billing system.

  Provides comprehensive billing functionality including currencies, billing profiles,
  orders, and invoices with manual bank transfer payments (Phase 1).

  ## Features

  - **Currencies**: Multi-currency support with exchange rates
  - **Billing Profiles**: User billing information (individuals & companies)
  - **Orders**: Order management with line items and status tracking
  - **Invoices**: Invoice generation with receipt functionality
  - **Bank Payments**: Manual bank transfer workflow

  ## System Enable/Disable

      # Check if billing is enabled
      PhoenixKitBilling.enabled?()

      # Enable/disable billing system
      PhoenixKitBilling.enable_system()
      PhoenixKitBilling.disable_system()

  ## Order Workflow

      # Create order
      {:ok, order} = Billing.create_order(user, %{...})

      # Confirm order
      {:ok, order} = Billing.confirm_order(order)

      # Generate invoice
      {:ok, invoice} = Billing.create_invoice_from_order(order)

      # Send invoice
      {:ok, invoice, _email_result} = Billing.send_invoice(invoice)

      # Mark as paid (generates receipt)
      {:ok, invoice} = Billing.mark_invoice_paid(invoice)
  """

  use PhoenixKit.Module
  use Gettext, backend: PhoenixKitBilling.Gettext

  import Ecto.Query, warn: false

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Permissions
  alias PhoenixKit.Utils.CountryData
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Number
  alias PhoenixKit.Utils.RecipientLocale
  alias PhoenixKit.Utils.UUID, as: UUIDUtils
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.BillingProfile
  alias PhoenixKitBilling.CheckoutClosing
  alias PhoenixKitBilling.Currency
  alias PhoenixKitBilling.DocumentBranding
  alias PhoenixKitBilling.EmailDefaults
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.Events
  alias PhoenixKitBilling.Invoice
  alias PhoenixKitBilling.InvoiceEvents
  alias PhoenixKitBilling.LockWait
  alias PhoenixKitBilling.NumberSequence
  alias PhoenixKitBilling.Order
  alias PhoenixKitBilling.OrderEvents
  alias PhoenixKitBilling.PaymentOption
  alias PhoenixKitBilling.ProviderRefunds
  alias PhoenixKitBilling.Providers
  alias PhoenixKitBilling.Providers.MinorUnits
  alias PhoenixKitBilling.TaxRate
  alias PhoenixKitBilling.Transaction
  alias PhoenixKitBilling.Workers.SubscriptionCharge
  alias PhoenixKitBilling.Workers.SubscriptionDunningWorker
  alias PhoenixKitWeb.Live.Settings.Organization

  require Logger

  import PhoenixKitBilling.LogBrief

  # How many numbers a create tries before it gives up on a run of taken ones.
  @number_attempts 20

  # Appended to the docs of the functions that take a document number.
  @numbering_note """
  The number comes from a per-year counter row that stays locked until the
  transaction that inserts the row commits. Called inside your own
  `Repo.transaction`, that is until yours commits, so keep it short: concurrent
  creates of the same kind wait for it. It needs the default READ COMMITTED
  isolation - under REPEATABLE READ or SERIALIZABLE a concurrent create raises
  a serialization failure (`40001`).
  """

  # For the creates and updates of an order or an invoice.
  @create_note """
  #{@numbering_note}
  A changeset that fails validation comes back as `{:error, changeset}` and
  leaves your transaction usable. So does a generated number that a row made
  outside the counter already has (an older node, a number typed by hand): the
  next one is tried (first lifting the counter to the highest number there is),
  up to #{@number_attempts} times; if all of those are taken it comes back as
  `{:error, changeset}` with an error on the number field, leaves your
  transaction usable and keeps the counter's progress. A number you supply that
  is taken, or any other failure in the database, comes back as
  `{:error, changeset}` too but aborts your transaction.
  """

  # For the functions that record money.
  @payment_note """
  #{@numbering_note}
  Any error aborts your transaction, as these write several rows together,
  except running out of attempts on taken transaction numbers: that returns
  `{:error, changeset}`, leaves your transaction usable and keeps the counter's
  progress.
  """

  # §13: namespace for the currency-table cache — see `children/0`,
  # `get_base_currency/0`, `get_currency_by_code/1`,
  # `invalidate_currency_cache/0`.
  @currency_cache_name :billing_currencies

  # ============================================
  # SYSTEM ENABLE/DISABLE
  # ============================================

  @impl PhoenixKit.Module
  @doc """
  Checks if the billing system is enabled.
  """
  def enabled? do
    Settings.get_boolean_setting("billing_enabled", false)
  rescue
    _ -> false
  end

  @impl PhoenixKit.Module
  def required_modules, do: ["emails"]

  @impl PhoenixKit.Module
  @doc """
  Enables the billing system.
  """
  def enable_system do
    result = Settings.update_boolean_setting_with_module("billing_enabled", true, "billing")
    refresh_dashboard_tabs()
    result
  end

  @impl PhoenixKit.Module
  @doc """
  Disables the billing system.
  """
  def disable_system do
    result = Settings.update_boolean_setting_with_module("billing_enabled", false, "billing")
    refresh_dashboard_tabs()
    result
  end

  defp refresh_dashboard_tabs do
    if Code.ensure_loaded?(PhoenixKit.Dashboard.Registry) and
         PhoenixKit.Dashboard.Registry.initialized?() do
      PhoenixKit.Dashboard.Registry.load_defaults()
    end
  end

  # ============================================
  # MODULE BEHAVIOUR CALLBACKS
  # ============================================

  @impl PhoenixKit.Module
  def module_key, do: "billing"

  # Project-extension catalog entry for the `phoenix_kit_projects` hub —
  # duck-typed contract (no dependency on that package, no `@impl`).
  # HONESTLY LABELED "Customer billing" (the design consult's hard
  # requirement): the tab shows the linked CUSTOMER's money, not a
  # per-project P&L. `rate_cents_per_hour` lives in this config so the
  # projects-side ledger→invoice bridge and the tab share one money
  # settings home.
  def phoenix_kit_project_extensions do
    [
      %{
        key: "billing_customer",
        name: "Customer billing",
        description: "Link a billing profile — the customer's invoices and orders in context",
        icon: "hero-banknotes",
        module_key: "billing",
        default_enabled: false,
        tabs: [
          %{
            key: "billing",
            label: "Billing",
            icon: "hero-banknotes",
            lv: PhoenixKitBilling.Web.ProjectBillingLive
          }
        ],
        config_schema: [
          %{key: "billing_profile_uuid", type: :string, label: "Billing profile UUID"},
          %{key: "rate_cents_per_hour", type: :number, label: "Rate (cents per hour)"}
        ],
        permission_actions: [:view]
      }
    ]
  end

  @impl PhoenixKit.Module
  def module_name, do: "Billing"

  @impl PhoenixKit.Module
  def version do
    Application.spec(:phoenix_kit_billing, :vsn) |> to_string()
  end

  @impl PhoenixKit.Module
  def route_module, do: PhoenixKitBilling.Web.Routes

  # §13: `Currency.present/3` makes up to three currency-table queries per
  # call, and a catalog page renders dozens of prices — this cache is what
  # turns that back into O(1) queries after the first miss per key. Picked
  # up automatically by `PhoenixKit.Supervisor` via
  # `PhoenixKit.ModuleRegistry.static_children/0` — no host wiring needed,
  # and it starts after `PhoenixKit.Cache.Registry` (a fixed, earlier
  # child of that same supervisor). See `get_base_currency/0` and
  # `get_currency_by_code/1` for what reads it, and `invalidate_currency_cache/0`
  # for what clears it.
  @impl PhoenixKit.Module
  def children do
    [
      Supervisor.child_spec(
        {PhoenixKit.Cache, name: @currency_cache_name, ttl: :timer.minutes(5)},
        id: :billing_currencies_cache
      )
    ]
  end

  # `phoenix_kit_payment_provider_configs` is core-created (V135); this
  # chain's V1 only ADOPTS it (stamps the `pkb_schema:` marker, changes
  # no shape) and owns its future evolution — see the moduledoc in
  # PhoenixKitBilling.Migrations. No application code reads or writes the
  # table yet; provider credentials still live in `phoenix_kit_settings`.
  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitBilling.Migrations

  @doc """
  The manifest of this module's tables, for `mix phoenix_kit.repair` and
  `mix phoenix_kit.doctor`; the manifest is the generated module this returns.
  """
  @impl PhoenixKit.Module
  def expected_schema, do: PhoenixKitBilling.ExpectedSchema

  # Without this the host's `:phoenix_kit_css_sources` compiler emits no
  # `@source` line for this package, so Tailwind never scans the billing
  # templates and purges every class they use out of the host's build.
  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_billing]

  # The print button and the copy buttons of the provider settings: what an
  # inline `onclick` used to do, which a nonce-based Content-Security-Policy
  # blocks. Core's `:phoenix_kit_js_sources` compiler folds the file into the
  # host's `phoenix_kit_modules.js`. It exports no hooks: one delegated click
  # listener acts on `data-pkb-print` and `data-pkb-copy`.
  @impl PhoenixKit.Module
  def js_sources do
    [
      %{
        app: :phoenix_kit_billing,
        file: "static/assets/phoenix_kit_billing.js",
        global: "PhoenixKitBillingHooks"
      }
    ]
  end

  # Every billing worker runs here. Declared, not left to the install notes: Oban
  # never runs a queue the node does not list, so renewals, dunning and the
  # durable events would wait forever without a word.
  @impl PhoenixKit.Module
  def oban_queues, do: [billing: 10]

  # The daily renewal run, declared so `mix phoenix_kit.install` / `update` write it
  # into the host's crontab instead of the host copying it from the worker's docs.
  # A cron job carries no args, which is the worker's batch clause: it fans out one
  # job per due subscription, and does nothing while billing is disabled. Dunning
  # has no cron of its own: the renewal run schedules it per subscription.
  @impl PhoenixKit.Module
  def oban_crons, do: [{"0 6 * * *", PhoenixKitBilling.Workers.SubscriptionRenewalWorker}]

  # The four financial emails, with sample variables, for core's email
  # preview (`/admin/settings/email-sending/preview`).
  @impl PhoenixKit.Module
  def email_templates, do: EmailDefaults.catalog_entries()

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: "billing",
      label: gettext("Billing"),
      icon: "hero-banknotes",
      description: gettext("Orders, invoices, billing profiles and multi-currency support"),
      # Base "billing" is admin-area READ access. Each sub-permission is a
      # capability this module checks itself (core enforces sub-implies-base).
      #
      # The split follows what an operator would actually delegate: someone
      # who chases invoices is not someone who rotates a payment provider's
      # API keys, and neither is necessarily allowed to refund an order.
      #
      # ⚠️ Upgrade: core auto-grants new sub-permissions to the Admin system
      # role only, so a CUSTOM role holding base "billing" keeps its reads
      # but loses mutations until an operator re-grants. Secure by default,
      # but a breaking authorization change - see AGENTS.md.
      sub_permissions: [
        %{
          key: "manage_orders",
          label: gettext("Manage orders"),
          description: gettext("Create, edit and cancel orders and their transactions")
        },
        %{
          key: "manage_invoices",
          label: gettext("Manage invoices"),
          description: gettext("Issue, edit and void invoices and credit notes")
        },
        %{
          key: "manage_subscriptions",
          label: gettext("Manage subscriptions"),
          description: gettext("Subscriptions and subscription types")
        },
        %{
          key: "manage_settings",
          label: gettext("Manage billing settings"),
          description:
            gettext("Payment providers and their credentials, currencies and tax settings")
        }
      ]
    }
  end

  @doc """
  Returns stats for the module card on the admin Modules page.

  Runs `get_config/0`, which issues three `count` queries (orders,
  invoices, currencies). This is invoked once per render of the admin
  Modules card, so the cost is bounded; it is not cached.
  """
  def module_stats do
    config = get_config()

    [
      %{label: gettext("Orders"), value: config[:orders_count] || 0},
      %{label: gettext("Invoices"), value: config[:invoices_count] || 0},
      %{label: gettext("Currencies"), value: config[:currencies_count] || 0}
    ]
  end

  @doc """
  Notification types this module contributes, collected by core's
  `Notifications.Types` via `function_exported?/3`.

  Admin and customer audiences are separate sub-types on purpose: an
  operator muting the invoice firehose must not also silence their own
  receipts, and a customer's invoice notice must not be governed by an
  admin-facing preference.

  ⚠️ These are the NOTIFY actions. Audit rows use DIFFERENT action strings
  (`billing.invoice_issued_audit` and friends): `Activity.log/1`
  auto-derives notifications from registered actions, so an audit row
  written with a notify action delivers a duplicate on top of the explicit
  fan-out.
  """
  @impl PhoenixKit.Module
  def notification_types do
    [
      %{
        key: "billing",
        label: "Billing",
        description: "Invoices, payments and subscriptions",
        actions: [],
        default: true,
        sub_types: [
          %{
            key: "invoices",
            label: "Invoices and payments",
            description: "An invoice was issued, paid, or a payment failed",
            actions: [
              "billing.invoice_issued",
              "billing.payment_received",
              "billing.payment_failed"
            ],
            default: true
          },
          %{
            key: "your_billing",
            label: "Your invoices and payments",
            description: "Confirmation of invoices and payments on your own account",
            actions: ["billing.your_invoice_issued", "billing.your_payment_received"],
            default: true
          }
        ]
      }
    ]
  end

  @impl PhoenixKit.Module
  def admin_tabs do
    [
      billing_tab!(
        id: :admin_billing,
        label: "Billing",
        icon: "hero-banknotes",
        path: "billing",
        priority: 520,
        level: :admin,
        permission: "billing",
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        live_view: {PhoenixKitBilling.Web.Index, :index}
      ),
      billing_tab!(
        id: :admin_billing_dashboard,
        label: "Dashboard",
        icon: "hero-chart-bar-square",
        path: "billing",
        priority: 521,
        level: :admin,
        permission: "billing",
        parent: :admin_billing,
        match: :exact,
        live_view: {PhoenixKitBilling.Web.Index, :index}
      ),
      billing_tab!(
        id: :admin_billing_orders,
        label: "Orders",
        icon: "hero-shopping-bag",
        path: "billing/orders",
        priority: 522,
        level: :admin,
        permission: "billing.manage_orders",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.Orders, :index}
      ),
      billing_tab!(
        id: :admin_billing_invoices,
        label: "Invoices",
        icon: "hero-document-text",
        path: "billing/invoices",
        priority: 523,
        level: :admin,
        permission: "billing.manage_invoices",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.Invoices, :index}
      ),
      billing_tab!(
        id: :admin_billing_transactions,
        label: "Transactions",
        icon: "hero-arrows-right-left",
        path: "billing/transactions",
        priority: 524,
        level: :admin,
        permission: "billing.manage_orders",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.Transactions, :index}
      ),
      billing_tab!(
        id: :admin_billing_subscriptions,
        label: "Subscriptions",
        icon: "hero-arrow-path",
        path: "billing/subscriptions",
        priority: 525,
        level: :admin,
        permission: "billing.manage_subscriptions",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.Subscriptions, :index}
      ),
      billing_tab!(
        id: :admin_billing_subscription_types,
        label: "Subscription Types",
        icon: "hero-rectangle-stack",
        path: "billing/subscription-types",
        priority: 526,
        level: :admin,
        permission: "billing.manage_subscriptions",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.SubscriptionTypes, :index}
      ),
      billing_tab!(
        id: :admin_billing_profiles,
        label: "Billing Profiles",
        icon: "hero-identification",
        path: "billing/profiles",
        priority: 527,
        level: :admin,
        permission: "billing.manage_orders",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.BillingProfiles, :index}
      ),
      billing_tab!(
        id: :admin_billing_currencies,
        label: "Currencies",
        icon: "hero-currency-dollar",
        path: "billing/currencies",
        priority: 528,
        level: :admin,
        permission: "billing.manage_settings",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.Currencies, :index}
      ),
      billing_tab!(
        id: :admin_billing_providers,
        label: "Payment Providers",
        icon: "hero-credit-card",
        path: "settings/billing/providers",
        priority: 529,
        level: :admin,
        permission: "billing.manage_settings",
        parent: :admin_billing,
        live_view: {PhoenixKitBilling.Web.ProviderSettings, :index}
      )
    ]
  end

  @impl PhoenixKit.Module
  def settings_tabs do
    [
      billing_tab!(
        id: :admin_settings_billing,
        label: "Billing",
        icon: "hero-banknotes",
        path: "billing",
        priority: 926,
        level: :admin,
        parent: :admin_settings,
        permission: "billing.manage_settings",
        match: :exact,
        live_view: {PhoenixKitBilling.Web.Settings, :index}
      )
    ]
  end

  @impl PhoenixKit.Module
  def user_dashboard_tabs do
    [
      billing_tab!(
        id: :dashboard_orders,
        label: "My Orders",
        icon: "hero-shopping-bag",
        path: "billing-orders",
        priority: 200,
        match: :prefix,
        group: :main,
        live_view: {PhoenixKitBilling.Web.UserOrders, :index},
        user_menu: &__MODULE__.user_menu_with_shop?/1
      ),
      billing_tab!(
        id: :dashboard_billing_profiles,
        label: "Billing Profiles",
        icon: "hero-identification",
        path: "billing-profiles",
        priority: 850,
        match: :prefix,
        group: :account,
        user_menu: &__MODULE__.user_menu_with_shop?/1
      )
    ]
  end

  @doc """
  Whether billing's user tabs ("My Orders", "Billing Profiles") are offered in
  the avatar dropdown (the `Tab` option `:user_menu`): only while the shop
  module is installed and enabled. Without a storefront a visitor has no
  orders of their own to look at, so the entries would be noise in every
  signed-in user's menu. The shop is found by its module key, duck-typed —
  billing does not depend on `phoenix_kit_ecommerce`.

  A core without the `:user_menu` option ignores the key, so this costs no
  core floor.
  """
  @spec user_menu_with_shop?(term()) :: boolean()
  def user_menu_with_shop?(_scope) do
    Permissions.feature_enabled?("shop")
  rescue
    _ -> false
  end

  # Builds a `Tab` with this module's gettext backend/domain defaults
  # merged in, so every tab's label resolves through the billing
  # catalogue without repeating the wiring at each call site. Explicit
  # values in `attrs` win over the defaults.
  defp billing_tab!(attrs) do
    [gettext_backend: PhoenixKitBilling.Gettext, gettext_domain: "default"]
    |> Keyword.merge(attrs)
    |> Tab.new!()
  end

  @impl PhoenixKit.Module
  @doc """
  Returns the current billing configuration.
  """
  def get_config do
    %{
      enabled: enabled?(),
      # §3.3: base = is_default row (billing_default_currency is no longer read)
      default_currency: base_currency_code(),
      tax_enabled: tax_enabled?(),
      default_tax_rate: setting_or_default("billing_default_tax_rate", "0"),
      invoice_prefix: setting_or_default("billing_invoice_prefix", "INV"),
      order_prefix: setting_or_default("billing_order_prefix", "ORD"),
      receipt_prefix: setting_or_default("billing_receipt_prefix", "RCP"),
      invoice_due_days: invoice_due_days(),
      orders_count: count_orders(),
      invoices_count: count_invoices(),
      currencies_count: count_currencies()
    }
  end

  # A setting row that exists with an empty value is read back as that empty
  # value (the cache holds it too), so the default has to be applied here.
  defp setting_or_default(key, default) do
    case Settings.get_setting_cached(key, default) do
      value when is_binary(value) ->
        if String.trim(value) == "", do: default, else: value

      _ ->
        default
    end
  end

  defp invoice_due_days do
    case Integer.parse(setting_or_default("billing_invoice_due_days", "14")) do
      {days, _} when days > 0 -> days
      _ -> 14
    end
  end

  @doc """
  Returns whether tax is enabled in billing settings.
  """
  def tax_enabled? do
    Settings.get_setting_cached("billing_tax_enabled", "false") == "true"
  end

  @doc """
  Returns the default tax rate as a Decimal (e.g., Decimal.new("0.20") for 20%).

  Uses the billing settings value, a percentage from 0 to 100 with a dot or a comma.
  A value that cannot be read so is logged and taxes nothing. When company country is
  configured, the suggested rate from BeamLabCountries can be applied via billing
  settings UI.
  """
  def get_tax_rate do
    case TaxRate.configured() do
      {:ok, rate} ->
        rate

      :error ->
        Logger.warning(
          "[Billing] billing_default_tax_rate #{inspect(TaxRate.stored())} cannot be read " <>
            "as a percentage from 0 to 100; no tax applied"
        )

        Decimal.new("0")
    end
  end

  @doc """
  Returns the rate a document for this billing profile is taxed at, as a fraction: the
  standard VAT rate of the profile's country, or `get_tax_rate/0` without a profile.
  Zero while tax is disabled.
  """
  @spec tax_rate_for(BillingProfile.t() | nil) :: Decimal.t()
  def tax_rate_for(%BillingProfile{country: country}) when is_binary(country) do
    if tax_enabled?(), do: Order.get_country_tax_rate(country), else: Decimal.new("0")
  end

  def tax_rate_for(_no_profile), do: get_tax_rate()

  @doc """
  Returns the default tax rate as integer percentage (e.g., 20 for 20%), the fraction
  of a percent dropped.
  """
  def get_tax_rate_percent do
    get_tax_rate() |> Decimal.mult(100) |> Decimal.round(0, :down) |> Decimal.to_integer()
  end

  @doc """
  Returns dashboard statistics.

  Revenue is per currency, never summed across currencies:
  `:paid_revenue_by_currency` (money received on paid invoices, `paid_amount`) and
  `:pending_revenue_by_currency` (what is still owed on sent and overdue invoices,
  `total - paid_amount`) are `[{currency_code, Decimal}]` lists, the base currency
  first. `:total_paid_revenue` and `:pending_revenue` are the base currency's figures
  (zero when it has none).
  """
  def get_dashboard_stats do
    today = Date.utc_today()
    start_of_month = Date.beginning_of_month(today)
    # §3.3: base = is_default row (billing_default_currency is no longer read)
    default_currency = dashboard_default_currency_code()

    paid_by_currency = calculate_paid_revenue() |> base_first(default_currency)
    pending_by_currency = calculate_pending_revenue() |> base_first(default_currency)

    %{
      total_orders: count_orders(),
      orders_this_month: count_orders_since(start_of_month),
      total_invoices: count_invoices(),
      invoices_this_month: count_invoices_since(start_of_month),
      # In the base currency only: amounts in different currencies do not add up.
      # The other currencies' figures are in the `*_by_currency` lists.
      total_paid_revenue: amount_in(paid_by_currency, default_currency),
      pending_revenue: amount_in(pending_by_currency, default_currency),
      paid_revenue_by_currency: paid_by_currency,
      pending_revenue_by_currency: pending_by_currency,
      paid_invoices_count: count_invoices_by_status("paid"),
      pending_invoices_count:
        count_invoices_by_status("sent") + count_invoices_by_status("overdue"),
      default_currency: default_currency
    }
  end

  # A failed dashboard-stat query used to rescue straight to a fallback
  # value with no log line - a real query error (bad connection, a
  # migration mid-flight, a locked table) rendered as "$0 pending
  # revenue" / "0 orders", indistinguishable from an actually-empty,
  # healthy system. The fallback value is still the right thing to show
  # (a stat tile crashing the whole admin dashboard over a transient
  # query error would be worse), but it needs to be a KNOWN degraded
  # value, not a silent one.
  defp dashboard_stat_fallback(label, fallback, error) do
    Logger.warning("[Billing] dashboard stat #{label} failed: #{Exception.message(error)}")
    fallback
  end

  # Same rescue-and-log treatment as the eight count/aggregate helpers
  # below: `get_base_currency/0` is a real query same as the rest, so a
  # transient failure here must not crash the whole dashboard render —
  # but it must not go silent either.
  defp dashboard_default_currency_code do
    base_currency_code()
  rescue
    e -> dashboard_stat_fallback("default_currency", nil, e)
  end

  # §3.3: base = is_default row. Shared by every non-stat reader that
  # used to fall back to the `billing_default_currency` setting (now
  # retired from code, though the setting row itself is not deleted —
  # that is a separate core-chain change). No literal fallback: `nil`
  # here means "no default currency configured at all", which a
  # changeset should reject loudly rather than paper over with a
  # made-up code.
  defp base_currency_code do
    case get_base_currency() do
      %{code: code} -> code
      nil -> nil
    end
  end

  defp count_orders do
    Order |> not_trashed() |> repo().aggregate(:count)
  rescue
    e -> dashboard_stat_fallback("count_orders", 0, e)
  end

  defp count_invoices do
    Invoice |> not_trashed() |> repo().aggregate(:count)
  rescue
    e -> dashboard_stat_fallback("count_invoices", 0, e)
  end

  defp count_currencies do
    Currency |> where([c], c.enabled == true) |> repo().aggregate(:count)
  rescue
    e -> dashboard_stat_fallback("count_currencies", 0, e)
  end

  defp count_orders_since(date) do
    Order
    |> not_trashed()
    |> where([o], o.inserted_at >= ^NaiveDateTime.new!(date, ~T[00:00:00]))
    |> repo().aggregate(:count)
  rescue
    e -> dashboard_stat_fallback("count_orders_since", 0, e)
  end

  defp count_invoices_since(date) do
    Invoice
    |> not_trashed()
    |> where([i], i.inserted_at >= ^NaiveDateTime.new!(date, ~T[00:00:00]))
    |> repo().aggregate(:count)
  rescue
    e -> dashboard_stat_fallback("count_invoices_since", 0, e)
  end

  defp count_invoices_by_status(status) do
    Invoice
    |> not_trashed()
    |> where([i], i.status == ^status)
    |> repo().aggregate(:count)
  rescue
    e -> dashboard_stat_fallback("count_invoices_by_status(#{status})", 0, e)
  end

  defp calculate_paid_revenue do
    Invoice
    |> not_trashed()
    |> where([i], i.status == "paid")
    |> group_by([i], i.currency)
    |> select([i], {i.currency, sum(i.paid_amount)})
    |> repo().all()
  rescue
    e -> dashboard_stat_fallback("calculate_paid_revenue", [], e)
  end

  # What is still owed, not the invoices' totals: a part-paid invoice counts its rest.
  defp calculate_pending_revenue do
    Invoice
    |> not_trashed()
    |> where([i], i.status in ["sent", "overdue"])
    |> group_by([i], i.currency)
    |> select([i], {i.currency, sum(i.total - coalesce(i.paid_amount, 0))})
    |> repo().all()
  rescue
    e -> dashboard_stat_fallback("calculate_pending_revenue", [], e)
  end

  defp base_first(rows, base) do
    rows
    |> Enum.map(fn {code, amount} -> {code, amount || Decimal.new(0)} end)
    |> Enum.reject(fn {_code, amount} -> Decimal.equal?(amount, 0) end)
    |> Enum.sort_by(fn {code, _amount} -> {code != base, code} end)
  end

  defp amount_in(rows, code) do
    case List.keyfind(rows, code, 0) do
      {_code, amount} -> amount
      nil -> Decimal.new(0)
    end
  end

  # ============================================
  # CURRENCIES
  # ============================================

  @doc """
  Lists all currencies with optional filters.

  ## Options
  - `:enabled` - Filter by enabled status
  - `:order_by` - Custom ordering
  """
  def list_currencies(opts \\ []) do
    query = Currency

    query =
      case Keyword.get(opts, :enabled) do
        true -> where(query, [c], c.enabled == true)
        false -> where(query, [c], c.enabled == false)
        _ -> query
      end

    query =
      case Keyword.get(opts, :order_by) do
        nil -> order_by(query, [c], [c.sort_order, c.code])
        custom -> order_by(query, ^custom)
      end

    repo().all(query)
  end

  @doc """
  Lists enabled currencies.
  """
  def list_enabled_currencies do
    list_currencies(enabled: true)
  end

  @doc """
  The staleness threshold (in days) past which `Currency.stale?/2` and
  `currencies_with_stale_rates/0` consider a rate stale (§6.2).

  Backed by the `"fx_rate_max_age_days"` setting; garbage or a value
  `<= 0` reads as the default 30 — a threshold that would make every
  rate instantly stale is worse than not having one at all.

  Reads through `Settings.get_setting_cached/2` — its OWN cache, not
  `:billing_currencies` (deliberately NOT reusing `with_currency_cache/2`
  here, despite the hot-path pressure documented on
  `Currency.present/3`'s live path: that cache is invalidated by CURRENCY
  writes, and an admin editing this setting has no reason to touch a
  currency row, so a threshold cached under that key could sit stale
  indefinitely. `Currency.present/3`'s own `maybe_warn_stale/1` is what
  keeps this cheap on the hot path instead — it memoizes the staleness
  VERDICT per process per currency code, so this function is only
  actually called once per code per process, not once per `present/3`
  call).
  """
  @spec fx_rate_max_age_days() :: pos_integer()
  def fx_rate_max_age_days do
    "fx_rate_max_age_days"
    |> Settings.get_setting_cached("30")
    |> Integer.parse()
    |> case do
      {days, _rest} when days > 0 -> days
      _ -> 30
    end
  end

  @doc """
  Currencies whose `exchange_rate` has not been touched within
  `fx_rate_max_age_days/0` (§6.2) — feeds the admin staleness banner.
  A stale rate keeps converting; this is only ever used to warn.
  """
  @spec currencies_with_stale_rates() :: [Currency.t()]
  def currencies_with_stale_rates do
    max_age_days = fx_rate_max_age_days()
    list_currencies() |> Enum.filter(&Currency.stale?(&1, max_age_days))
  end

  @doc """
  Gets the default currency.
  """
  def get_default_currency do
    Currency
    |> where([c], c.is_default == true)
    |> repo().one()
  end

  @doc """
  The shop's base currency — the `is_default` row.

  Authoring and admin paths (a product's stored price, an order's own
  `currency` before display, anywhere the number being handled is the
  base amount rather than something being shown to a shopper) call this
  directly. Unlike `get_display_currency/0`, it never depends on the
  request: the base currency is a property of the shop, not of who is
  looking at it right now (§4.2).

  Cached (§13): `Currency.present/3` calls this — through
  `resolve_display_currency/1` — on every single price it converts, and
  a catalog page converts dozens of prices per render. `get_default_currency/0`
  itself stays a direct, uncached query (unchanged, on purpose — some
  callers legitimately want the guarantee of a fresh read); this function
  reuses it as the query underneath its own cache rather than duplicating
  the `Ecto` query. See `invalidate_currency_cache/0` for what clears the
  cache and when.
  """
  @spec get_base_currency() :: Currency.t() | nil
  def get_base_currency do
    with_currency_cache(:base, fn -> get_default_currency() end)
  end

  @doc """
  The currency to SHOW and CHARGE for the current request.

  Resolves the request-scoped code set by the host app (a Plug/`on_mount`
  hook calling `PhoenixKitBilling.Currency.put_request_currency/1` — see
  its docs) through `resolve_display_currency/1`, falling back to the
  base currency per §6.3. Call this wherever a price is about to be
  shown to (or charged from) the current shopper; call `get_base_currency/0`
  instead for anything that reads or writes the stored, base-currency
  amount.
  """
  @spec get_display_currency() :: Currency.t() | nil
  def get_display_currency, do: resolve_display_currency(Currency.get_request_currency())

  @doc """
  Resolves a display-currency CODE to a `%Currency{}`, fail-safe per §6.3.

  `nil` (no request override) or the base currency's own code resolve to
  the base, silently — that is the expected, unremarkable case, not a
  failure worth a log line. Any other code resolves to itself only if it
  is a currency this shop actually knows about, has enabled, and carries
  a usable (positive) exchange rate; anything short of that — unknown
  code, disabled currency, missing or non-positive rate — falls back to
  the base currency rather than raising or showing a broken price, and
  logs exactly ONE warning per process per offending code (tracked via
  the process dictionary key `{:phoenix_kit_billing_fx_warned, code}`),
  so a page that calls this many times over one request does not flood
  the log for the same unresolvable code.
  """
  @spec resolve_display_currency(String.t() | nil) :: Currency.t() | nil
  def resolve_display_currency(nil), do: get_base_currency()

  def resolve_display_currency(code) when is_binary(code) do
    base = get_base_currency()

    cond do
      is_nil(base) ->
        nil

      base.code == code ->
        base

      true ->
        case get_currency_by_code(code) do
          %Currency{enabled: true, exchange_rate: %Decimal{} = rate} = currency ->
            if Decimal.compare(rate, 0) == :gt do
              currency
            else
              fallback_to_base(base, code, "non-positive exchange rate")
            end

          %Currency{enabled: false} ->
            fallback_to_base(base, code, "disabled")

          %Currency{} ->
            fallback_to_base(base, code, "no exchange rate")

          nil ->
            fallback_to_base(base, code, "unknown currency")
        end
    end
  end

  defp fallback_to_base(base, code, reason) do
    warned_key = {:phoenix_kit_billing_fx_warned, code}

    unless Process.get(warned_key) do
      Process.put(warned_key, true)

      Logger.warning(
        "[Billing] display currency #{code} unusable (#{reason}); falling back to base #{base.code}"
      )
    end

    base
  end

  @doc """
  Gets a currency by ID or UUID.
  """
  def get_currency(id) when is_binary(id) do
    if UUIDUtils.valid?(id) do
      repo().get_by(Currency, uuid: id)
    else
      nil
    end
  end

  def get_currency(_), do: nil

  @doc """
  Gets a currency by ID or UUID, raises if not found.
  """
  def get_currency!(id) do
    case get_currency(id) do
      nil -> raise Ecto.NoResultsError, queryable: Currency
      currency -> currency
    end
  end

  @doc """
  Gets a currency by code.

  Cached (§13) alongside `get_base_currency/0`, under the same
  `#{inspect(@currency_cache_name)}` namespace — `resolve_display_currency/1`
  calls this for every non-base code `Currency.present/3` resolves.
  """
  def get_currency_by_code(code) do
    upcased = String.upcase(code)

    with_currency_cache(upcased, fn ->
      Currency
      |> where([c], c.code == ^upcased)
      |> repo().one()
    end)
  end

  # §13 cache helper shared by `get_base_currency/0` and
  # `get_currency_by_code/1`. A dedicated sentinel (rather than `nil`)
  # distinguishes "not cached yet" from "cached, and the answer is nil" —
  # a currency table with no default row, or a code nothing matches, is a
  # real answer worth caching too, not just a cache miss to retry forever.
  defp with_currency_cache(key, query_fun) do
    cache_miss = :__cache_not_found__

    case PhoenixKit.Cache.get(@currency_cache_name, key, cache_miss) do
      ^cache_miss ->
        value = query_fun.()
        PhoenixKit.Cache.put(@currency_cache_name, key, value)
        value

      value ->
        value
    end
  end

  # §4.1, §13: clears the WHOLE currency cache namespace rather than one
  # key, because `set_default_currency/1` can change every row's
  # `exchange_rate` in one call (renormalization) — invalidating only the
  # promoted code would leave every OTHER currency's cached rate stale.
  # In-process only: this clears the cache on the node that made the
  # write. That is not as narrow as it sounds — the cache is one named
  # `PhoenixKit.Cache` GenServer (and one ETS table) per BEAM node, not
  # per process, so every process on that node (every request, every
  # LiveView, every `Task`) shares it and sees the clear immediately, no
  # TTL wait involved. What stays invisible until the `ttl` (5 minutes)
  # expires is a write this cache never gets told about at all: a SECOND
  # web node, or anything outside this application entirely (a `mix run`
  # script, a direct SQL `UPDATE`) — the same bound
  # `Settings.get_setting_cached/2`'s cache accepts, and the right
  # tradeoff for a single-node stand. A currency write followed
  # immediately by a read that must see it (this package's own test for
  # exactly that, "resolves on every call") has to go through
  # `update_currency/2` or one of the other three writers below, not a
  # raw `Repo.update_all`.
  # `PhoenixKit.Cache.clear/1` is a cast. The `stats/1` call that follows is
  # a barrier: the cache GenServer handles messages from this process in
  # order, so by the time `stats/1` returns the clear HAS been applied —
  # which is what lets `maybe_broadcast_currencies_changed/1` promise a
  # subscriber a fresh read (§4.2.1 item 5). Without it the broadcast could
  # overtake the clear and a subscriber's re-read would hit the stale entry.
  # `stats/1` already guards a missing/unavailable cache process on its own
  # (returns a default map instead of raising), so no extra guard is needed
  # here.
  defp invalidate_currency_cache do
    PhoenixKit.Cache.clear(@currency_cache_name)
    _ = PhoenixKit.Cache.stats(@currency_cache_name)
    :ok
  end

  # Only clears the cache when the write actually happened — an
  # `{:error, changeset}` (or any other non-`:ok` shape) changed nothing
  # in the table, so there is nothing stale to evict.
  defp maybe_invalidate_currency_cache({:ok, _} = result) do
    invalidate_currency_cache()
    result
  end

  defp maybe_invalidate_currency_cache(result), do: result

  # §4.2.1 item 5: announce AFTER the cache is cleared (the pipe order in the
  # four currency writers is load-bearing), so a subscriber that
  # re-resolves on receipt cannot read the stale entry.
  defp maybe_broadcast_currencies_changed({:ok, %Currency{} = currency} = result) do
    Events.broadcast_currencies_changed(currency)
    result
  end

  defp maybe_broadcast_currencies_changed(result), do: result

  @doc """
  Creates a currency.
  """
  def create_currency(attrs) do
    %Currency{}
    |> Currency.changeset(attrs)
    |> stamp_rate_change(:insert)
    |> repo().insert()
    |> maybe_invalidate_currency_cache()
    |> maybe_broadcast_currencies_changed()
  end

  @doc """
  Updates a currency.
  """
  def update_currency(%Currency{} = currency, attrs) do
    currency
    |> Currency.changeset(attrs)
    |> stamp_rate_change(:update)
    |> write_currency()
    |> maybe_invalidate_currency_cache()
    |> maybe_broadcast_currencies_changed()
  end

  # A change of `enabled` or `is_default` is decided on the stored row, under its lock:
  # the caller's struct may be older than the day the currency became the default.
  defp write_currency(%Ecto.Changeset{changes: changes} = changeset)
       when is_map_key(changes, :enabled) or is_map_key(changes, :is_default) do
    repo().transaction(fn ->
      stored = locked_currency(changeset.data.uuid)

      changeset
      |> Currency.check_default_stays_enabled(stored)
      |> repo().update(stale_error_field: :uuid)
      |> case do
        {:ok, updated} -> updated
        {:error, refused} -> repo().rollback(refused)
      end
    end)
  end

  defp write_currency(changeset), do: repo().update(changeset, stale_error_field: :uuid)

  defp locked_currency(uuid),
    do: Currency |> where([c], c.uuid == ^uuid) |> lock("FOR UPDATE") |> repo().one()

  # §6.2: `rate_updated_at` dates the RATE. On an UPDATE, stamp only when
  # the changeset really changes `exchange_rate` — otherwise the column
  # just repeats `updated_at` (which moves on a symbol or sort-order
  # edit) and stops answering the one question it exists for: when was
  # this rate last touched.
  #
  # On an INSERT, always stamp — a row's rate was set right now, by
  # definition, so there is no "did it change" question to ask.
  # `fetch_change/2` alone would get this wrong: `cast/3` only records a
  # change when the cast value differs from the STRUCT's current field
  # value, and a fresh `%Currency{}` already defaults `exchange_rate` to
  # exactly `"1.0"` — so a caller that explicitly passes `"1.0"` (the
  # bulk import always does; the add-currency form starts pre-filled at
  # it) produces a changeset with NO recorded change on `exchange_rate`
  # at all, and the row would go live with `rate_updated_at: nil` — the
  # worst possible reading for a staleness column.
  defp stamp_rate_change(%Ecto.Changeset{} = changeset, :insert) do
    Ecto.Changeset.put_change(changeset, :rate_updated_at, DateTime.utc_now(:second))
  end

  defp stamp_rate_change(%Ecto.Changeset{} = changeset, :update) do
    case Ecto.Changeset.fetch_change(changeset, :exchange_rate) do
      {:ok, _new_rate} ->
        Ecto.Changeset.put_change(changeset, :rate_updated_at, DateTime.utc_now(:second))

      :error ->
        changeset
    end
  end

  @doc """
  Sets a currency as default.

  Promoting a currency renormalizes every currency's `exchange_rate`
  against it as the new base FIRST, via a raw `update_all` that bypasses
  `Currency.changeset/2` entirely (no changeset touches this step at
  all) — only THEN is the promoted row itself updated through the
  changeset, in step 3 below, pinning its own rate to exactly `1.0`. That
  order is the invariant the currency design spec fixes in §3.2 ("the
  base currency's rate must be 1.0"). Renormalizing is a division by
  every rate's ratio to the new base, so no conversion result changes:
  only the displayed numbers become honest about which currency is the
  base.

  Refuses a `nil` or non-positive `exchange_rate` on `currency` with
  `{:error, :invalid_base_rate}` instead of dividing every other rate by
  zero.

  NOTE: `Currency.changeset/2` deliberately does NOT validate "the
  default currency's rate is 1.0". `set_default_currency/1` promotes
  through that same changeset (`update!/1` inside the transaction below),
  so a changeset-level check would also block promoting a currency whose
  own stored rate happens to be wrong — exactly the operation a host
  needs to fix that. The invariant is enforced here, procedurally,
  instead: renormalize, then promote at `1.0`.

  The struct the caller passes may be STALE by the time step 3 runs —
  most importantly when the caller is re-promoting the currency that is
  ALREADY the default (fixing its rate without switching currencies,
  e.g. a one-off renormalization task): step 2's `update_all` has just
  set that very row's `is_default` to `false` in the database, but the
  passed-in struct's own `is_default` field still reads `true` from
  before the call. `Ecto.Changeset.cast/3` compares a field's new value
  against the struct's OWN current value, not a fresh read of the row —
  sees `true -> true`, decides nothing changed, and never puts
  `:is_default` in the changeset's `changes`, so the `UPDATE` it emits
  never touches that column. Left uncorrected, the row stays `false`
  from step 2 and nothing is left default at all. Step 3 therefore
  RELOADS the row before building the promote changeset, and forces both
  `:is_default` and `:exchange_rate` into the changeset regardless of
  what the reloaded row already says — belt-and-braces, since step 1's
  renormalization also just changed this same row's rate out from under
  any struct captured before the transaction.
  """
  def set_default_currency(%Currency{exchange_rate: rate} = currency) do
    if is_nil(rate) or Decimal.compare(rate, 0) != :gt do
      {:error, :invalid_base_rate}
    else
      repo().transaction(fn ->
        lock_currencies!()

        # 0. Reload before doing anything else: the caller's struct can be
        #    stale by the time this transaction actually starts (another
        #    process changed the row in between), so the guard above,
        #    checked against the CALLER's copy, is re-checked here against
        #    what the database currently holds — the value step 1 is about
        #    to divide every rate by.
        fresh_before = repo().get_by(Currency, uuid: currency.uuid)

        if is_nil(fresh_before), do: repo().rollback(:not_found)

        if is_nil(fresh_before.exchange_rate) or
             Decimal.compare(fresh_before.exchange_rate, 0) != :gt do
          repo().rollback(:invalid_base_rate)
        end

        base_rate = fresh_before.exchange_rate

        # 1. Renormalize every rate against the new base, past the
        #    changeset — ratios are preserved, so no converted price
        #    moves. Shared with `change_base_currency/2` (see
        #    `renormalize_all_rates!/1`'s own doc for the
        #    `rate_actually_changes?` reasoning).
        {rate_actually_changes?, now} = renormalize_all_rates!(base_rate)

        # 2. Clear the previous default.
        Currency
        |> where([c], c.is_default == true)
        |> repo().update_all(set: [is_default: false])

        # 3. Promote, pinning the base rate to exactly 1.0 (also enables
        #    it). Shared with `change_base_currency/2` — see
        #    `promote_to_base!/3`'s own doc for why it reloads the row
        #    and forces both fields into the changeset regardless of
        #    what that reload already reports.
        promote_to_base!(currency.uuid, rate_actually_changes?, now)
      end)
      |> maybe_invalidate_currency_cache()
      |> maybe_broadcast_currencies_changed()
    end
  end

  @doc """
  Changes the shop's base currency — an OPERATION (§4.9), not a toggle.

  Changing the base without repricing the catalog is a silent
  re-pricing of the whole shop: the number `138.00` stored on a
  product does not change, only its MEANING does (it quietly stops
  being dollars and starts being euros), and no database notices that
  on its own.

  Billing owns only the two steps that are actually about the currency
  table:

    1. renormalize every currency's `exchange_rate` by dividing it by
       the new base's CURRENT rate (§3.2) — real-world ratios are
       preserved, only which currency reads `1.0` changes;
    5. promote the new base, pinning its rate to exactly `1.0`.

  §4.9's steps 2-4 (recompute `price`/`compare_at_price`/`cost_per_item`
  and the fixed option-price modifiers on every catalog item; recompute
  every shipping method's price and its three thresholds; stamp the new
  base code onto every item) belong to whichever package owns the
  catalog and shipping data today — `phoenix_kit_catalogue`, not this
  one. Billing cannot reach those tables and must not try to. The
  CALLER supplies that work as `opts[:reprice]`, a 3-arity
  `(old_base_code, new_base_code, multiplier) -> {:ok, term} | {:error, term}`
  function invoked INSIDE this same transaction, strictly AFTER step 1
  (so it sees already-renormalized rates) and strictly BEFORE step 5
  (so an `{:error, _}` it returns rolls back the renormalization too —
  the catalog and the currency table can never end up disagreeing about
  which currency is base). Both packages resolve
  `PhoenixKit.RepoHelper.repo()` to the same host repo module, so a
  `:reprice` implementation's own repo calls join this transaction
  automatically, with no extra plumbing.

  `multiplier` is the new base's PRE-operation rate — the exact same
  value this function returns as `:rate` below — handed to the callback
  explicitly because it is NOT derivable from inside the transaction
  once step 1 has run: by then, EVERY rate has already been
  renormalized, including the new base's own (now `1.000000`) and the
  old base's (now the reciprocal of the very multiplier a repricing
  implementation needs). A callback that tried to look either of those
  up would find a plausible-looking number that is simply wrong — a
  trap that fires once, in someone else's code, long after this
  function was written. Passing the multiplier closes that off: a
  repricing implementation multiplies its stored prices by it directly
  and never has to reach for a currency row at all.

  `opts[:catalog_size]` — a non-negative integer the caller MUST
  supply; its absence refuses with `{:error, :catalog_size_unknown}`
  ("I don't know how many products there are" is not permission to
  proceed), and a negative value refuses with
  `{:error, :invalid_catalog_size}` (a caller error, not permission to
  skip repricing). When it is greater than zero and no `:reprice` is
  given, refuses with `{:error, :reprice_required}` — a silent
  shop-wide re-pricing is exactly what this function exists to prevent.
  An empty catalog (`catalog_size: 0`) has nothing to reprice, so
  `:reprice` is optional there.

  Refuses `{:error, :unknown_currency}` (no such code),
  `{:error, :currency_not_usable}` (disabled, or `exchange_rate` not
  `> 0`), and `{:error, :already_base}` (already the default) before
  touching anything, and re-checks the same three guards on a freshly
  reloaded row once inside the transaction (the same staleness guard
  `set_default_currency/1` uses, for the same reason: another process
  could have changed the row between the pre-check and the transaction
  actually starting).

  Carts and orders are NEVER touched (§4.9 step 6) — they carry their
  own frozen `currency`/`exchange_rate` (§4.4, §4.5), which is the
  entire point of freezing them; this function does not even reference
  either schema.

  On success, returns `{:ok, %{old_base: <the PREVIOUS base's code>,
  rate: <the divisor every OTHER currency's rate was just divided by —
  the new base's own PRE-operation rate>}}`. `:reprice` needs exactly
  that ratio to convert `old_base_code`-denominated prices into
  `new_base_code`.
  """
  @spec change_base_currency(String.t(), keyword()) ::
          {:ok, %{old_base: String.t(), rate: Decimal.t()}} | {:error, term()}
  def change_base_currency(new_base_code, opts \\ []) do
    reprice = Keyword.get(opts, :reprice)
    catalog_size = Keyword.get(opts, :catalog_size)

    with :ok <- validate_reprice_requirement(catalog_size, reprice),
         {:ok, new_base} <- fetch_currency_for_base_change(new_base_code),
         {:ok, result} <- do_change_base_currency(new_base, reprice) do
      # §4.2.1 item 5: the SAME cache-then-broadcast sequence (and the SAME
      # helpers) every other currency writer uses — this one rewrites
      # EVERY row, the largest change this module can make, so every
      # open storefront tab (subscribed since E2 for exactly this: a
      # rate edit re-renders live, no reload) needs to hear about it
      # too, not just single-currency writes. The newly promoted base's
      # OWN code is the payload `Events.broadcast_currencies_changed/1`
      # expects — not the public `%{old_base:, rate:}` result below,
      # which deliberately does NOT flow through here (it would silently
      # no-op against `maybe_broadcast_currencies_changed/1`'s
      # `%Currency{}` match).
      {:ok, result.promoted}
      |> maybe_invalidate_currency_cache()
      |> maybe_broadcast_currencies_changed()

      {:ok, %{old_base: result.old_base, rate: result.rate}}
    end
  end

  defp validate_reprice_requirement(nil, _reprice), do: {:error, :catalog_size_unknown}

  defp validate_reprice_requirement(catalog_size, _reprice)
       when is_integer(catalog_size) and catalog_size < 0 do
    {:error, :invalid_catalog_size}
  end

  defp validate_reprice_requirement(catalog_size, nil)
       when is_integer(catalog_size) and catalog_size > 0 do
    {:error, :reprice_required}
  end

  defp validate_reprice_requirement(catalog_size, _reprice) when is_integer(catalog_size),
    do: :ok

  defp fetch_currency_for_base_change(code) do
    case repo().get_by(Currency, code: String.upcase(code)) do
      nil -> {:error, :unknown_currency}
      %Currency{is_default: true} -> {:error, :already_base}
      %Currency{enabled: false} -> {:error, :currency_not_usable}
      %Currency{exchange_rate: rate} when is_nil(rate) -> {:error, :currency_not_usable}
      %Currency{exchange_rate: rate} = currency -> currency_if_usable_rate(currency, rate)
    end
  end

  defp currency_if_usable_rate(currency, rate) do
    if Decimal.compare(rate, 0) == :gt do
      {:ok, currency}
    else
      {:error, :currency_not_usable}
    end
  end

  defp do_change_base_currency(%Currency{} = new_base, reprice) do
    repo().transaction(fn ->
      lock_currencies!()

      # Reload before doing anything else: the row fetched above can be
      # stale by the time this transaction actually starts (mirrors
      # `set_default_currency/1`'s own guard, for the same reason).
      fresh_new_base = repo().get_by!(Currency, uuid: new_base.uuid)
      validate_fresh_new_base!(fresh_new_base)

      old_base =
        case get_default_currency() do
          nil -> repo().rollback(:no_base_currency)
          %Currency{} = base -> base
        end

      base_rate = fresh_new_base.exchange_rate

      # 1. Renormalize every rate against the new base (§3.2, §4.9 step
      #    1). Shared with `set_default_currency/1` — see
      #    `renormalize_all_rates!/1`'s own doc. No `enabled` filter: a
      #    disabled currency's rate is still real data and still gets
      #    renormalized.
      {rate_actually_changes?, now} = renormalize_all_rates!(base_rate)

      # §4.9 steps 2-4: the CALLER's job. Runs strictly after step 1
      # (rates are already renormalized — `base_rate` below is the
      # multiplier a repricing implementation needs, and it is handed
      # over explicitly because it stops being derivable from the table
      # itself the moment step 1 finishes: the new base's own rate now
      # reads `1.0`, and the old base's reads the RECIPROCAL of this
      # multiplier, not the multiplier itself) and strictly before step
      # 5 (the currency table's own `is_default` has not moved yet) —
      # `Repo.rollback/1` unwinds this whole transaction on `{:error, _}`,
      # so a repricing failure can never leave the catalog and the
      # currency table disagreeing about which currency is base.
      run_reprice!(reprice, old_base.code, fresh_new_base.code, base_rate)

      # 5. Clear the previous default, then promote the new one at
      #    exactly 1.0. Shared with `set_default_currency/1` — see
      #    `promote_to_base!/3`'s own doc.
      Currency
      |> where([c], c.is_default == true)
      |> repo().update_all(set: [is_default: false])

      promoted = promote_to_base!(fresh_new_base.uuid, rate_actually_changes?, now)

      %{old_base: old_base.code, rate: base_rate, promoted: promoted}
    end)
  end

  # Re-checks the three guards `fetch_currency_for_base_change/1` already
  # checked, against a freshly-reloaded row — the pre-check can be stale
  # by the time this transaction actually starts.
  defp validate_fresh_new_base!(%Currency{} = fresh_new_base) do
    cond do
      fresh_new_base.is_default ->
        repo().rollback(:already_base)

      is_nil(fresh_new_base.exchange_rate) or
          Decimal.compare(fresh_new_base.exchange_rate, 0) != :gt ->
        repo().rollback(:currency_not_usable)

      not fresh_new_base.enabled ->
        repo().rollback(:currency_not_usable)

      true ->
        :ok
    end
  end

  defp run_reprice!(nil, _old_base_code, _new_base_code, _multiplier), do: :ok

  defp run_reprice!(fun, old_base_code, new_base_code, multiplier) do
    case fun.(old_base_code, new_base_code, multiplier) do
      {:ok, _} -> :ok
      {:error, reason} -> repo().rollback(reason)
    end
  end

  # The first statement of every transaction that writes several currency rows
  # (`set_default_currency/1`, `change_base_currency/2`, a rate refresh): one lock
  # order for all of them, by uuid, which no edit changes, so that two never wait for
  # each other. No condition on a column an edit does change: after a wait a row comes
  # back as it was committed, and one that stopped matching would be left out.
  defp lock_currencies! do
    Currency |> order_by([c], asc: c.uuid) |> lock("FOR UPDATE") |> repo().all()
  end

  # Shared by `set_default_currency/1` and `change_base_currency/2` —
  # both renormalize EVERY currency's `exchange_rate` by dividing it by
  # the same `base_rate` (the new base's own pre-operation rate), so a
  # future fix to one path must not be able to miss the other.
  #
  # §6.2: dividing every rate by 1 is the identity — nothing numerically
  # moves anywhere (the re-promote-the-current-default case, or a
  # `change_base_currency/2` call whose target happens to already carry
  # rate `1.0`). Computed from the PRE-renormalization `base_rate`
  # because after this function runs, the promoted row's own rate always
  # reads back as exactly 1.0 regardless of scenario (it divided itself
  # by itself) — a reload afterward can never be used as the signal.
  #
  # This can produce one rare FALSE POSITIVE, never a false negative: a
  # `base_rate` merely close to 1 (e.g. `1.0000001`) counts as "not 1"
  # and re-dates every row, even though rounding to the stored precision
  # (6 decimals) can leave some row's displayed rate numerically
  # unchanged. Re-dating a rate that happened not to move is harmless
  # (the row genuinely WAS recomputed against a new base); erasing a
  # real staleness signal would not be — so this flag only ever errs
  # toward "changed".
  #
  # Returns `{rate_actually_changes?, now}` for the caller to pass into
  # `promote_to_base!/3` unchanged — one instant for the whole operation,
  # not N independently-timed ones.
  defp renormalize_all_rates!(base_rate) do
    now = DateTime.utc_now(:second)
    rate_actually_changes? = not Decimal.equal?(base_rate, Decimal.new("1"))

    base_rate
    |> renormalize_all_rates_query(rate_actually_changes?, now)
    |> repo().update_all([])

    {rate_actually_changes?, now}
  end

  defp renormalize_all_rates_query(base_rate, true = _rate_actually_changes?, now) do
    from(c in Currency,
      update: [
        set: [
          exchange_rate: fragment("round(? / ?, 6)", c.exchange_rate, type(^base_rate, :decimal)),
          rate_updated_at: ^now
        ]
      ]
    )
  end

  defp renormalize_all_rates_query(base_rate, false = _rate_actually_changes?, _now) do
    from(c in Currency,
      update: [
        set: [
          exchange_rate: fragment("round(? / ?, 6)", c.exchange_rate, type(^base_rate, :decimal))
        ]
      ]
    )
  end

  # Shared by `set_default_currency/1` and `change_base_currency/2` —
  # both promote the currency at `uuid` to default the same way, pinning
  # its rate to exactly 1.0. Reloads the row itself rather than trusting
  # a struct the caller captured earlier: whichever step ran immediately
  # before this one may have just changed this very row (its own rate,
  # via `renormalize_all_rates!/1`; or, for the row that WAS the base,
  # the `is_default` clear that runs right before this call), and
  # `Ecto.Changeset.cast/3` only records a "change" when the cast value
  # differs from the struct's CURRENT field value — so both `:is_default`
  # and `:exchange_rate` are forced into the changeset regardless of
  # what the reload already (mis)reports, or the `UPDATE` this emits
  # could end up not touching one of them at all. `rate_updated_at` is
  # NOT decided by `stamp_rate_change/2` here: `force_change/3` above
  # always injects `:exchange_rate` into `changes`, so `fetch_change/2`
  # would always say "changed" — exactly the false positive
  # `rate_actually_changes?` (computed once, upstream, in
  # `renormalize_all_rates!/1`) exists to avoid.
  defp promote_to_base!(uuid, rate_actually_changes?, now) do
    changeset =
      Currency
      |> repo().get_by!(uuid: uuid)
      |> Currency.changeset(%{is_default: true, enabled: true, exchange_rate: Decimal.new("1.0")})
      |> Ecto.Changeset.force_change(:is_default, true)
      |> Ecto.Changeset.force_change(:exchange_rate, Decimal.new("1.0"))

    changeset =
      if rate_actually_changes? do
        Ecto.Changeset.put_change(changeset, :rate_updated_at, now)
      else
        changeset
      end

    repo().update!(changeset)
  end

  @doc """
  Deletes a currency.

  The default currency and currencies referenced by orders cannot be deleted.
  """
  def delete_currency(%Currency{} = currency) do
    repo().transaction(fn -> delete_locked_currency(currency) end)
    |> maybe_invalidate_currency_cache()
    |> maybe_broadcast_currencies_changed()
  end

  # Whether it is the default is read from the stored row: the struct may be older.
  defp delete_locked_currency(%Currency{} = currency) do
    stored = locked_currency(currency.uuid) || currency

    cond do
      stored.is_default ->
        repo().rollback(:is_default)

      order_count_for_currency(currency.code) > 0 ->
        repo().rollback(:currency_in_use)

      true ->
        case repo().delete(currency, stale_error_field: :uuid) do
          {:ok, deleted} -> deleted
          {:error, changeset} -> repo().rollback(changeset)
        end
    end
  end

  defp order_count_for_currency(code) do
    from(o in Order, where: o.currency == ^code, select: count(o.uuid))
    |> repo().one()
  end

  @doc """
  Refreshes `phoenix_kit_currencies.exchange_rate` from the optional
  `:fx_rate_provider` hook (per-domain-currency spec §6.1).

  Rates stay MANUAL by default (the admin form at `web/currencies.ex`) —
  this function exists only for a host that has explicitly configured a
  feed and is not called from anywhere in this package on its own; the
  mix task `phoenix_kit_billing.refresh_fx_rates` is the intended trigger,
  and nothing schedules it.

  ## The hook

      config :phoenix_kit, :fx_rate_provider, {MyApp.FxFeed, :fetch_rates}

  Matches the `:canonical_host_resolver` / `:sitemap_domains_provider`
  convention already accepted in this application (a bare `{mod, fun}`
  tuple, not a 3-element MFA with baked-in args) — nothing new to invent.
  The function is called with NO arguments (`apply(mod, fun, [])`) and
  must return a PLAIN MAP of `%{"CODE" => rate}`, one entry per currency
  it has an opinion about; `rate` may be a `Decimal`, a `float`, an
  `integer` or a `binary` (whatever the provider's own API hands back).
  Prefer `Decimal` or a `binary` when the provider author has a choice —
  a `float` carries its own binary-imprecision, which this function
  cannot undo, only round.

  Currency codes are case-normalized (`String.upcase/1`) before anything
  else, so a provider returning both `"eur"` and `"EUR"` collapses to a
  single entry for `"EUR"` rather than writing (and broadcasting) twice.

  Absent config resolves to `{:error, :no_provider}` — an explicit
  answer, never a silent no-op success.

  Each rate is in units of its currency per one unit of the base currency as
  it is when the function is called. If the base is another one by the time the
  rates are written, nothing is written, on a dry run too, and the answer is
  `{:error, {:base_currency_changed, asked_for, now}}`. The function is not
  called again here: a feed with the base fixed in its own settings would still
  answer for the old one. A feed that asks billing for the base reads
  `get_default_currency/0`: the cached `get_base_currency/0` can be behind a
  change made on another node.

  ## Validation — refused WHOLE, nothing partially applied

  Every entry is checked BEFORE any write happens, against the SAME
  database snapshot the writes below then use (see "Atomicity"). A
  provider returning even one bad entry refuses the entire batch with
  `{:error, {:invalid_rates, issues}}`, where `issues` is
  `[%{code: code, reason: reason}, ...]` — one entry per problem found,
  not just the first — and the table is left untouched:

    * `reason: :unknown_currency` — this shop has no currency with that
      code;
    * `reason: :invalid_rate` — the value could not be parsed as a
      number at all;
    * `reason: :non_positive_rate` — parsed fine, but `<= 0` (a bad feed
      writing a zero rate would divide-by-zero the storefront the next
      time `Currency.present/3` converts through it);
    * `reason: :rate_too_small` — parsed fine and is `> 0`, but
      `phoenix_kit_currencies.exchange_rate` is `numeric(15,6)`: a value
      like `0.0000001` rounds to exactly `0.000000` once it lands in
      that column — the same divide-by-zero `:non_positive_rate` exists
      to prevent, reached through the column's precision instead of the
      raw value;
    * `reason: :rate_too_large` — rounds (at 6 decimal places) to `1e9`
      or more, which `numeric(15,6)` (9 integer digits, 6 fractional)
      cannot hold at all; Postgres itself raises `numeric field
      overflow` on a write this large, which this check catches before
      that write is ever attempted;
    * `reason: :invalid_code` — the map key itself was not a string.

  The BASE currency (`is_default: true`) is never written — its rate is
  `1.0` by definition and renormalization on a base change depends on
  that staying true. An entry for the base is silently accepted (not an
  error) and reported back under `:skipped_base` instead.

  Other malformed shapes, checked before any per-entry validation runs:

    * the provider's return value is not a map at all —
      `{:error, {:invalid_provider_response, raw}}` (`raw` is exactly
      what the provider returned, for debugging a provider that, say,
      signals its own failure as `{:error, reason}` instead of the map
      this hook expects);
    * the provider raises — `{:error, {:provider_raised, message}}`;
    * the provider exits — `{:error, {:provider_exited, reason}}`.

  ## Atomicity

  Validation and (on success) every write run inside ONE
  `repo().transaction/1`, whose first statement locks every currency row
  (`SELECT ... FOR UPDATE`, ordered by uuid). `set_default_currency/1` and
  `change_base_currency/2` open with the same statement, so either of them has
  fully committed before this function reads anything, or it waits until this
  transaction ends, and neither can deadlock with it. The base currency is the
  `is_default` row among the locked ones, read as committed: a refresh that
  waited for a change of the base sees the new base, and writes nothing (see
  "The hook"). A lock-free read would not give that guarantee, and neither would a lock
  on the rows `WHERE is_default` alone: after a wait, the old base no longer
  matches and the new one is not returned either.

  The known codes come from the same locked rows. If any write fails after
  others in the same batch already succeeded (an unexpected DB-level error —
  the precision checks above are what keep this from happening on any input
  this function itself rejects), the whole transaction rolls back rather than
  leaving a partial write committed.

  ## Writing, and announcing it AFTER it is real

  Accepted rates are written ONE AT A TIME through `update_currency/2`
  — never a direct `Repo` write — so `rate_updated_at` gets stamped the
  same way a manual admin edit stamps it. A write that itself fails —
  `update_currency/2` returning `{:error, reason}`, or raising — rolls
  back the whole transaction and surfaces as
  `{:error, {:write_failed, code, reason}}` rather than crashing this
  function outright.

  `update_currency/2` ALSO invalidates the currency cache and broadcasts
  `currencies_changed` on every write, same as it does for a manual
  edit — but that happens DURING this function's transaction, before it
  is known to ever commit. Under real Postgres (not the single shared
  connection this file's own tests run against) a subscriber reacting
  to that broadcast right then, under READ COMMITTED, cannot see this
  still-open transaction's write — it re-reads the PRE-refresh row and
  repopulates the cache with it, right as the cache was just cleared for
  the opposite reason. Nothing would invalidate or broadcast again on
  its own afterward, so that stale entry would sit there until an
  unrelated write happened to clear it — not a rollback edge case, the
  NORMAL every-thing-worked path, defeating the exact live re-render
  this cache/broadcast pair exists to provide (§4.2.1, stage E2).

  So once `repo().transaction/1` has returned `{:ok, _}` — the write is
  REALLY committed, not merely executed inside a transaction something
  later in the batch could still roll back — this function invalidates
  the cache and broadcasts `currencies_changed` again itself, once per
  code it actually wrote, using the same clear-applied-before-broadcast
  barrier every other writer in this module relies on
  (`invalidate_currency_cache/0`). `update_currency/2`'s own
  in-transaction pair becomes harmless noise once this runs: any
  subscriber that reacted to it too early and cached the pre-refresh
  rate gets corrected by this clear, and the broadcast that follows is
  the one every subscriber can actually trust — the property that was
  broken is restored by reacting a second time, not by trying to
  suppress the first.

  On a rolled-back batch (invalid data, or a write that failed) there is
  nothing to announce here — an in-transaction broadcast that fired
  before the failure already went out for a change that never
  persisted, but every subscriber that reacted to it read the
  UNCHANGED table (the write it announced never survived to be read)
  and rendered the unchanged price; the only cost is one wasted
  re-render, not a wrong one. `:dry_run` writes nothing, so nothing is
  announced there either.

  ## Options

    * `:dry_run` (default `false`) — runs the full fetch-and-validate
      pass inside the same transaction (so a bad provider is still
      caught and reported) but performs no writes; the transaction
      commits with nothing to commit. On success returns
      `{:ok, %{dry_run: true, would_update: [%{code:, previous_rate:, new_rate:}, ...], skipped_base: [code, ...]}}`
      instead of the normal
      `%{updated: [%{code:, previous_rate:, new_rate:}, ...], skipped_base: [code, ...]}`.
  """
  @spec refresh_rates_from_provider(keyword()) :: {:ok, map()} | {:error, term()}
  def refresh_rates_from_provider(opts \\ []) do
    case Application.get_env(:phoenix_kit, :fx_rate_provider) do
      {mod, fun} ->
        # The quotes are for the base of this moment, not of the moment they are written.
        asked_for = stored_base_code()
        mod |> call_fx_rate_provider(fun) |> apply_provider_rates(asked_for, opts)

      _ ->
        {:error, :no_provider}
    end
  end

  # From the table, not the cache, which may be behind a change of the base.
  defp stored_base_code,
    do: repo().one(from(c in Currency, where: c.is_default, select: c.code))

  defp call_fx_rate_provider(mod, fun) do
    {:ok, apply(mod, fun, [])}
  rescue
    error -> {:error, {:provider_raised, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:provider_exited, reason}}
  end

  defp apply_provider_rates({:error, _} = error, _asked_for, _opts), do: error

  defp apply_provider_rates({:ok, raw}, _asked_for, _opts) when not is_map(raw) do
    {:error, {:invalid_provider_response, raw}}
  end

  defp apply_provider_rates({:ok, raw}, asked_for, opts) do
    dry_run? = Keyword.get(opts, :dry_run, false)
    normalized = normalize_provider_keys(raw)

    fn -> classify_and_apply_provider_rates(normalized, asked_for, dry_run?) end
    |> repo().transaction()
    |> announce_committed_fx_rates()
  end

  # See the moduledoc's "Writing, and announcing it AFTER it is real" for
  # why this exists: `update_currency/2`'s own invalidate+broadcast runs
  # DURING the transaction above, before it is known to ever commit, and
  # under real Postgres that is early enough for a subscriber to
  # repopulate the cache with the pre-refresh row. This re-announces
  # once the write is REALLY committed — nothing to do for a rolled-back
  # batch or a dry run, neither of which wrote anything.
  defp announce_committed_fx_rates({:ok, %{updated: updated} = result}) when updated != [] do
    invalidate_currency_cache()

    Enum.each(updated, fn %{code: code} ->
      Events.broadcast_currencies_changed(%Currency{code: code})
    end)

    {:ok, result}
  end

  defp announce_committed_fx_rates(result), do: result

  # Read fresh INSIDE the transaction, not reused from before it opened —
  # see the moduledoc's "Atomicity" section. Both the skip/accept/reject
  # decision below and (on the write path) the writes themselves are
  # backed by this same snapshot, locked before anything is decided.
  defp classify_and_apply_provider_rates(normalized, asked_for, dry_run?) do
    currencies = lock_currencies!()
    base = Enum.find(currencies, & &1.is_default)
    ensure_quoted_base!(base, asked_for)
    known_by_code = Map.new(currencies, &{&1.code, &1})

    classified = Enum.map(normalized, &classify_provider_entry(&1, base, known_by_code))
    issues = for {:error, code, reason} <- classified, do: %{code: code, reason: reason}

    if issues != [] do
      repo().rollback({:invalid_rates, issues})
    else
      accepted = for {:ok, currency, rate} <- classified, do: {currency, rate}
      skipped_base = for {:skip, code, :base_currency} <- classified, do: code

      apply_accepted_fx_rates(accepted, skipped_base, dry_run?)
    end
  end

  # Another base divides prices by another rate: these quotes would price them wrongly.
  defp ensure_quoted_base!(base, asked_for) do
    now = base && base.code

    if now != asked_for,
      do: repo().rollback({:base_currency_changed, asked_for, now})
  end

  defp apply_accepted_fx_rates(accepted, skipped_base, true = _dry_run?) do
    would_update =
      Enum.map(accepted, fn {currency, rate} ->
        %{code: currency.code, previous_rate: currency.exchange_rate, new_rate: rate}
      end)

    %{dry_run: true, would_update: would_update, skipped_base: skipped_base}
  end

  defp apply_accepted_fx_rates(accepted, skipped_base, false = _dry_run?) do
    updated = Enum.map(accepted, fn {currency, rate} -> write_fx_rate!(currency, rate) end)
    %{updated: updated, skipped_base: skipped_base}
  end

  # Rolls the enclosing transaction back on a write failure instead of
  # returning an error tuple to a caller that isn't set up to handle
  # one mid-`Enum.map/2` — `apply_accepted_fx_rates/3`'s write branch is
  # already inside `repo().transaction/1` (see `apply_provider_rates/2`).
  defp write_fx_rate!(currency, rate) do
    case write_fx_rate(currency, rate) do
      {:ok, entry} -> entry
      {:error, reason} -> repo().rollback(reason)
    end
  end

  # Never a hard `{:ok, _} = ...` match: a changeset rejection (unexpected —
  # everything reaching here already passed classification) or a raised
  # DB-level error (e.g. a value this function's own checks somehow missed)
  # both come back as a tagged error the caller rolls the transaction back
  # with, instead of crashing this function outright (§ moduledoc "Writing").
  defp write_fx_rate(%Currency{} = currency, rate) do
    previous_rate = currency.exchange_rate

    case update_currency(currency, %{exchange_rate: rate}) do
      {:ok, updated_currency} ->
        {:ok, %{code: updated_currency.code, previous_rate: previous_rate, new_rate: rate}}

      {:error, reason} ->
        {:error, {:write_failed, currency.code, reason}}
    end
  rescue
    error -> {:error, {:write_failed, currency.code, Exception.message(error)}}
  end

  # Case-normalizes STRING keys only (binary codes are what this hook's
  # contract expects) so `"eur"` and `"EUR"` collapse to one entry before
  # classification ever runs — a raw `Enum.map/2` over the provider's map
  # would otherwise treat them as two different currencies and write (and
  # broadcast) the same row twice. A non-string key is left as-is;
  # `classify_provider_entry/3`'s own catch-all clause reports it as
  # `:invalid_code`.
  defp normalize_provider_keys(raw) do
    Enum.reduce(raw, %{}, fn
      {code, value}, acc when is_binary(code) -> Map.put(acc, String.upcase(code), value)
      {code, value}, acc -> Map.put(acc, code, value)
    end)
  end

  defp classify_provider_entry({code, value}, base, known_by_code) when is_binary(code) do
    cond do
      base != nil and base.code == code ->
        {:skip, code, :base_currency}

      not Map.has_key?(known_by_code, code) ->
        {:error, code, :unknown_currency}

      true ->
        case parse_fx_rate(value) do
          {:ok, rate} -> classify_fx_rate(code, rate, known_by_code)
          :error -> {:error, code, :invalid_rate}
        end
    end
  end

  defp classify_provider_entry({code, _value}, _base, _known_by_code) do
    {:error, inspect(code), :invalid_code}
  end

  defp classify_fx_rate(code, rate, known_by_code) do
    cond do
      not fx_rate_positive?(rate) ->
        {:error, code, :non_positive_rate}

      (reason = fx_rate_column_precision_error(rate)) != nil ->
        {:error, code, reason}

      true ->
        {:ok, Map.fetch!(known_by_code, code), rate}
    end
  end

  defp parse_fx_rate(%Decimal{} = rate), do: {:ok, rate}
  defp parse_fx_rate(n) when is_float(n), do: {:ok, Decimal.from_float(n)}
  defp parse_fx_rate(n) when is_integer(n), do: {:ok, Decimal.new(n)}

  defp parse_fx_rate(s) when is_binary(s) do
    case Decimal.parse(s) do
      {%Decimal{} = rate, ""} -> {:ok, rate}
      _ -> :error
    end
  end

  defp parse_fx_rate(_), do: :error

  defp fx_rate_positive?(%Decimal{} = rate) do
    Decimal.compare(rate, 0) == :gt
  rescue
    _error -> false
  end

  # `phoenix_kit_currencies.exchange_rate` is `numeric(15,6)` — 9 integer
  # digits, 6 fractional (confirmed against Postgres directly: casting
  # `1000000000` — 10^9 — to `numeric(15,6)` raises "numeric field
  # overflow ... must round to an absolute value less than 10^9", and
  # `0.0000001` silently rounds to `0.000000`). A rate that parses and is
  # genuinely `> 0` can still be unusable once it lands in that column —
  # too small and it rounds away to nothing (the exact divide-by-zero
  # `:non_positive_rate` exists to prevent, just reached through a
  # different door); too large and Postgres raises rather than returning
  # a changeset error. Both are checked here, BEFORE any write is
  # attempted, using the same rounding (`:half_up`, matching what
  # Postgres itself does at the halfway point) the column will apply.
  @fx_rate_column_scale 6
  @fx_rate_column_max Decimal.new("1000000000")

  defp fx_rate_column_precision_error(rate) do
    rounded = Decimal.round(rate, @fx_rate_column_scale, :half_up)

    cond do
      Decimal.compare(rounded, 0) != :gt -> :rate_too_small
      Decimal.compare(rounded, @fx_rate_column_max) != :lt -> :rate_too_large
      true -> nil
    end
  rescue
    _error -> :invalid_rate
  end

  # ============================================
  # BILLING PROFILES
  # ============================================

  @doc """
  Lists billing profiles with optional filters.

  ## Options
  - `:user_uuid` - Filter by user UUID
  - `:type` - Filter by type ("individual" or "company")
  - `:search` - Search in name/email/company fields
  - `:page` - Page number
  - `:per_page` - Items per page
  - `:preload` - Associations to preload
  """
  def list_billing_profiles(opts \\ []) do
    BillingProfile
    |> filter_by_user_uuid(Keyword.get(opts, :user_uuid))
    |> filter_by_type(Keyword.get(opts, :type))
    |> filter_by_search(Keyword.get(opts, :search))
    |> order_by([bp], desc: bp.is_default, desc: bp.inserted_at)
    |> maybe_preload(Keyword.get(opts, :preload))
    |> repo().all()
  end

  defp filter_by_user_uuid(query, nil), do: query

  defp filter_by_user_uuid(query, user_uuid) do
    user_uuid = extract_user_uuid(user_uuid)
    where(query, [bp], bp.user_uuid == ^user_uuid)
  end

  defp filter_by_type(query, nil), do: query
  defp filter_by_type(query, type), do: where(query, [bp], bp.type == ^type)

  defp filter_by_search(query, nil), do: query
  defp filter_by_search(query, ""), do: query

  defp filter_by_search(query, search) do
    search_term = "%#{search}%"

    where(
      query,
      [bp],
      ilike(bp.first_name, ^search_term) or
        ilike(bp.last_name, ^search_term) or
        ilike(bp.email, ^search_term) or
        ilike(bp.company_name, ^search_term)
    )
  end

  defp maybe_preload(query, nil), do: query
  defp maybe_preload(query, preloads), do: preload(query, ^preloads)

  @doc """
  Lists billing profiles for a user (shorthand).
  """
  def list_user_billing_profiles(user_uuid) do
    list_billing_profiles(user_uuid: user_uuid)
  end

  @doc """
  Lists billing profiles with count for pagination.
  """
  def list_billing_profiles_with_count(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)
    offset = (page - 1) * per_page

    base_query = BillingProfile

    base_query =
      case Keyword.get(opts, :type) do
        nil -> base_query
        type -> where(base_query, [bp], bp.type == ^type)
      end

    base_query =
      case Keyword.get(opts, :search) do
        nil ->
          base_query

        "" ->
          base_query

        search ->
          search_term = "%#{search}%"

          where(
            base_query,
            [bp],
            ilike(bp.first_name, ^search_term) or
              ilike(bp.last_name, ^search_term) or
              ilike(bp.email, ^search_term) or
              ilike(bp.company_name, ^search_term)
          )
      end

    total = repo().aggregate(base_query, :count, :uuid)

    preloads = Keyword.get(opts, :preload, [])

    profiles =
      base_query
      |> order_by([bp], desc: bp.is_default, desc: bp.inserted_at)
      |> limit(^per_page)
      |> offset(^offset)
      |> preload(^preloads)
      |> repo().all()

    {profiles, total}
  end

  @doc """
  Gets the default billing profile for a user.

  Saving keeps one default per user; should older data still hold several,
  the most recently updated one is returned instead of raising.
  """
  def get_default_billing_profile(user_uuid) do
    user_uuid = extract_user_uuid(user_uuid)

    BillingProfile
    |> where([bp], bp.user_uuid == ^user_uuid and bp.is_default == true)
    |> order_by([bp], desc: bp.updated_at, desc: bp.inserted_at)
    |> limit(1)
    |> repo().one()
  end

  @doc """
  Gets a billing profile by ID or UUID, returns nil if not found.
  """
  def get_billing_profile(id) when is_binary(id) do
    if UUIDUtils.valid?(id) do
      repo().get_by(BillingProfile, uuid: id)
    else
      nil
    end
  end

  def get_billing_profile(_), do: nil

  @doc """
  Gets a billing profile by ID or UUID, raises if not found.
  """
  def get_billing_profile!(id) do
    case get_billing_profile(id) do
      nil -> raise Ecto.NoResultsError, queryable: BillingProfile
      profile -> profile
    end
  end

  @doc """
  Returns a changeset for billing profile form.
  """
  def change_billing_profile(%BillingProfile{} = profile, attrs \\ %{}) do
    BillingProfile.changeset(profile, attrs)
  end

  @doc """
  Creates a billing profile.
  """
  def create_billing_profile(user_or_uuid, attrs) do
    user_uuid = extract_user_uuid(user_or_uuid)

    result =
      %BillingProfile{}
      |> BillingProfile.changeset(
        # Atom keys (as the moduledoc shows) and the string key added here would
        # be a mixed-key map, which `cast/3` refuses.
        attrs
        |> stringify_keys()
        |> Map.put("user_uuid", user_uuid)
      )
      |> save_keeping_one_default(&repo().insert(&1))

    # If this is the first profile, make it default
    case result do
      {:ok, profile} ->
        Events.broadcast_profile_created(profile)

        if count_user_profiles(user_uuid) == 1 do
          set_default_billing_profile(profile)
        else
          {:ok, profile}
        end

      error ->
        error
    end
  end

  @doc """
  Updates a billing profile.

  `is_default: true` in `attrs` makes the profile the default even when the given
  struct already shows it, since the stored row may say otherwise by now: a form saved
  with the box ticked means what it shows, also when only another field was edited.
  Without `is_default` in `attrs` the flag is left as it is.
  """
  def update_billing_profile(%BillingProfile{} = profile, attrs) do
    result =
      profile
      |> BillingProfile.changeset(attrs)
      |> write_asked_default()
      |> save_keeping_one_default(&repo().update(&1, stale_error_field: :uuid))

    case result do
      {:ok, updated_profile} ->
        Events.broadcast_profile_updated(updated_profile)
        {:ok, updated_profile}

      error ->
        error
    end
  end

  @doc """
  Deletes a billing profile.
  """
  def delete_billing_profile(%BillingProfile{} = profile) do
    result = repo().delete(profile)

    case result do
      {:ok, deleted_profile} ->
        Events.broadcast_profile_deleted(deleted_profile)
        {:ok, deleted_profile}

      error ->
        error
    end
  end

  @doc """
  Sets a billing profile as default.

  The flag is written even when the given struct already shows it: the stored row
  may say otherwise by now. Nothing else of the struct is written or validated. A
  profile that is gone is refused with `{:error, changeset}`, and the current default
  stays.
  """
  def set_default_billing_profile(%BillingProfile{} = profile) do
    repo().transaction(fn ->
      # Clear existing default for user
      BillingProfile
      |> where([bp], bp.user_uuid == ^profile.user_uuid and bp.is_default == true)
      |> repo().update_all(set: [is_default: false])

      # The clear above reaches this row too, so an unchanged field must still be
      # written, or the user is left with no default.
      profile
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.force_change(:is_default, true)
      |> repo().update(stale_error_field: :uuid)
      |> case do
        {:ok, updated} -> updated
        {:error, changeset} -> repo().rollback(changeset)
      end
    end)
  end

  # A default asked for is written though the struct shows it already: `cast/3` sees
  # no change there.
  defp write_asked_default(%Ecto.Changeset{params: %{"is_default" => _}} = changeset) do
    if Ecto.Changeset.get_field(changeset, :is_default) == true,
      do: Ecto.Changeset.force_change(changeset, :is_default, true),
      else: changeset
  end

  defp write_asked_default(changeset), do: changeset

  # A user has one default profile: saving a profile that becomes the default
  # clears the flag on the user's other profiles in the same transaction, as
  # `set_default_billing_profile/1` does.
  defp save_keeping_one_default(changeset, save) do
    if Ecto.Changeset.get_change(changeset, :is_default) == true do
      repo().transaction(fn ->
        case save.(changeset) do
          {:ok, profile} ->
            clear_other_defaults(profile)
            profile

          {:error, changeset} ->
            repo().rollback(changeset)
        end
      end)
    else
      save.(changeset)
    end
  end

  defp clear_other_defaults(%BillingProfile{uuid: uuid, user_uuid: user_uuid}) do
    BillingProfile
    |> where([bp], bp.user_uuid == ^user_uuid and bp.is_default == true and bp.uuid != ^uuid)
    |> repo().update_all(set: [is_default: false])
  end

  defp count_user_profiles(user_uuid) do
    user_uuid = extract_user_uuid(user_uuid)

    BillingProfile
    |> where([bp], bp.user_uuid == ^user_uuid)
    |> repo().aggregate(:count)
  end

  # ============================================
  # ORDERS
  # ============================================

  @doc """
  Lists all orders with optional filters.

  Orders in the trash are left out. `trashed: :only` lists just the trash,
  `trashed: :include` both.
  """
  def list_orders(filters \\ %{}) do
    Order
    |> apply_order_filters(filters)
    |> order_by([o], desc: o.inserted_at)
    |> preload([:billing_profile])
    |> repo().all()
  end

  @doc """
  Lists orders for a specific user.

  Takes the same filters as `list_orders/1`, so the trash is left out by default.
  The `:invoices` of an order preloaded through `:preload` leave the trash out
  too: this is the list a customer sees.
  """
  def list_user_orders(user_uuid, filters \\ %{}, opts \\ []) do
    user_uuid = extract_user_uuid(user_uuid)
    preloads = opts |> Keyword.get(:preload, []) |> without_trashed_invoices()

    Order
    |> where([o], o.user_uuid == ^user_uuid)
    |> apply_order_filters(filters)
    |> order_by([o], desc: o.inserted_at)
    |> preload(^preloads)
    |> repo().all()
  end

  @doc """
  Lists orders with count for pagination.

  Orders in the trash are left out, and not counted. `trashed: :only` lists just
  the trash (the one trashed last first), `trashed: :include` both.
  """
  def list_orders_with_count(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)
    offset = (page - 1) * per_page
    search = Keyword.get(opts, :search)
    status = Keyword.get(opts, :status)
    trashed = trashed_option(opts)

    base_query = scope_trashed(Order, trashed)

    base_query =
      case status do
        nil -> base_query
        status -> where(base_query, [o], o.status == ^status)
      end

    base_query =
      case search do
        nil ->
          base_query

        "" ->
          base_query

        search ->
          search_term = "%#{search}%"

          base_query
          |> join(:left, [o], u in assoc(o, :user))
          |> where(
            [o, u],
            ilike(o.order_number, ^search_term) or
              ilike(u.email, ^search_term)
          )
      end

    total = repo().aggregate(base_query, :count, :uuid)

    preloads = Keyword.get(opts, :preload, [])

    orders =
      base_query
      |> order_listing(trashed)
      |> limit(^per_page)
      |> offset(^offset)
      |> preload(^preloads)
      |> repo().all()

    {orders, total}
  end

  @doc """
  Gets an order by ID or UUID.
  """
  def get_order!(id) do
    case get_order(id) do
      nil -> raise Ecto.NoResultsError, queryable: Order
      order -> order
    end
  end

  @doc """
  Gets an order by ID or UUID with optional preloads.
  """
  def get_order(id, opts \\ [])

  def get_order(id, opts) when is_binary(id) do
    preloads = Keyword.get(opts, :preload, [:billing_profile])

    if UUIDUtils.valid?(id) do
      Order
      |> where([o], o.uuid == ^id)
      |> preload(^preloads)
      |> repo().one()
    else
      nil
    end
  end

  def get_order(_, _opts), do: nil

  @doc """
  Gets an order by order number.
  """
  def get_order_by_number(order_number) do
    Order
    |> where([o], o.order_number == ^order_number)
    |> preload([:billing_profile])
    |> repo().one()
  end

  @doc """
  Gets an order by UUID with optional preloads.
  Used for public-facing URLs to prevent ID enumeration.

  An order in the trash is not found, as it is on any other customer-facing
  page; pass `trashed: :include` to find it. The `:invoices` of a `:preload`
  leave the trash out too.
  """
  def get_order_by_uuid(uuid, opts \\ []) do
    preloads = opts |> Keyword.get(:preload, [:billing_profile]) |> without_trashed_invoices()

    Order
    |> scope_trashed(trashed_option(opts))
    |> where([o], o.uuid == ^uuid)
    |> preload(^preloads)
    |> repo().one()
  end

  @doc """
  Creates an order for a user.

  #{@create_note}
  """
  def create_order(user_or_uuid, attrs) do
    user_uuid = extract_user_uuid(user_or_uuid)
    config = get_config()

    # String keys throughout: the caller's atom keys and the string ones added
    # here would be a mixed-key map, which `cast/3` refuses.
    attrs =
      attrs
      |> stringify_keys()
      |> Map.put("user_uuid", user_uuid)
      |> maybe_set_default_currency()
      |> maybe_set_billing_snapshot()

    with %{} = attrs <- attrs do
      insert_order(attrs, config)
    end
  end

  # `maybe_set_billing_snapshot/1` returns an error tuple when the chosen
  # billing profile has vanished; passing that to a changeset would raise.
  #
  # A number the caller supplied is kept (and lifts the counter, see
  # `insert_numbered/4`); otherwise one is generated.
  defp insert_order(attrs, config) do
    {source, attrs} = number_source(attrs, :order_number, "order_number")

    build = fn number ->
      attrs = if number, do: Map.put(attrs, "order_number", number), else: attrs
      Order.changeset(%Order{}, attrs)
    end

    # PubSub after the transaction that inserts the order has ended - the
    # commit, unless the caller's own transaction encloses this call.
    case insert_numbered(build, "order", config.order_prefix, :order_number, source) do
      {:ok, order} ->
        Events.broadcast_order_created(order)
        {:ok, order}

      error ->
        error
    end
  end

  @doc """
  Creates an order from attributes (user_uuid included in attrs).

  #{@create_note}
  """
  def create_order(attrs) when is_map(attrs) do
    config = get_config()

    # Resolve user_uuid from attrs
    user_uuid = Map.get(attrs, :user_uuid) || Map.get(attrs, "user_uuid")

    attrs =
      attrs
      |> stringify_keys()
      |> Map.put("user_uuid", user_uuid)
      |> maybe_set_default_currency()
      |> maybe_set_billing_snapshot()

    with %{} = attrs <- attrs do
      insert_order(attrs, config)
    end
  end

  @doc """
  Returns an order changeset for form building.
  """
  def change_order(%Order{} = order, attrs \\ %{}) do
    Order.changeset(order, attrs)
  end

  @doc """
  Updates an order.

  A new `order_number` of this year's shape with the configured prefix
  (`PREFIX-YYYY-NNNN`) lifts the year's counter to at least its NNNN, so the
  counter never reaches it.

  Takes a row lock on the order and decides on the stored row, not the struct's:
  the order must still be a `draft` or `pending` one, and the status may only
  move forward from the stored status (see `Order.changeset/2`). The attrs are
  applied to the stored row.

  The frozen `base_currency`, `exchange_rate` and `base_total` follow the amount,
  unless the attrs name one of them. A new total is converted at the order's own
  rate; a base total that was never known stays unknown. Another currency leaves the rate and the base total unknown (`nil`), except
  the base currency itself, which takes the rate one.

  The total and the currency cannot change while the order has an invoice that is
  neither void nor in the trash: a settled invoice settles its order, so the order
  would end up paid for an amount nobody billed. Void or trash the invoice first.

  ## Options

    * `:expected_currency` - the currency the amounts in the attrs were made in. If
      the stored order is in another one (case aside), nothing is written and
      `{:error, :order_currency_changed}` is returned.

  Returns `{:ok, order}`, `{:error, :order_not_editable}`,
  `{:error, :order_amount_invoiced}`, `{:error, :order_trashed}` for an order in
  the trash (checked on the stored row too), `{:error, :not_found}` when the order
  is gone, or `{:error, changeset}`. Refusals are returned, not rolled back, so a
  transaction of the caller's stays usable.
  """
  def update_order(order, attrs, opts \\ [])

  def update_order(%Order{trashed_at: %DateTime{}}, _attrs, _opts), do: {:error, :order_trashed}

  def update_order(%Order{} = order, attrs, opts) do
    # Decided on the stored row, under its lock: the struct may be from before
    # another admin cancelled, confirmed or paid the order, and neither the
    # editable check nor the forward-only status rule may run on that.
    result =
      unwrap_transaction(fn ->
        case lock_order(order, attrs) do
          nil -> {:error, :not_found}
          locked -> update_expected_order(locked, attrs, opts[:expected_currency])
        end
      end)

    case result do
      {:ok, updated_order} ->
        Events.broadcast_order_updated(updated_order)
        {:ok, updated_order}

      error ->
        error
    end
  end

  # Decided on the locked row. An order that takes no edit at all says that first.
  defp update_expected_order(locked, attrs, expected) do
    if is_binary(expected) and Order.editable?(locked) and not Order.trashed?(locked) and
         String.upcase(to_string(locked.currency)) != String.upcase(expected),
       do: {:error, :order_currency_changed},
       else: update_locked_order(locked, attrs)
  end

  defp update_locked_order(%Order{trashed_at: %DateTime{}}, _attrs), do: {:error, :order_trashed}

  defp update_locked_order(locked, attrs) do
    if Order.editable?(locked) do
      # Update billing_snapshot if billing_profile_uuid changed
      attrs = maybe_update_billing_snapshot(locked, attrs)
      changeset = locked |> Order.changeset(attrs) |> keep_base_figures(attrs)

      with :ok <- ensure_amount_not_invoiced(changeset) do
        update_numbered_locked(changeset, order_number: "order")
      end
    else
      {:error, :order_not_editable}
    end
  end

  # The frozen base figures describe the order's amount in its currency, so they
  # move with either, unless the caller gives its own. Today's rate is never used,
  # as the order was not priced at it: another currency leaves them unknown.
  defp keep_base_figures(%Ecto.Changeset{changes: changes} = changeset, attrs) do
    cond do
      names_any?(attrs, [:base_currency, :exchange_rate, :base_total]) -> changeset
      currency_changed?(changeset) -> base_figures_for_currency(changeset)
      Map.has_key?(changes, :total) -> base_figures_for_total(changeset)
      true -> changeset
    end
  end

  # "usd" for "USD" is the same money.
  defp currency_changed?(%{changes: %{currency: new}, data: %{currency: old}})
       when is_binary(new) and is_binary(old),
       do: String.upcase(new) != String.upcase(old)

  defp currency_changed?(%{changes: changes}), do: Map.has_key?(changes, :currency)

  defp base_figures_for_currency(changeset) do
    {rate, base_total} =
      if in_base_currency?(changeset),
        do: {Decimal.new(1), Ecto.Changeset.get_field(changeset, :total)},
        else: {nil, nil}

    changeset
    |> Ecto.Changeset.put_change(:exchange_rate, rate)
    |> Ecto.Changeset.put_change(:base_total, base_total)
  end

  # An order with no base currency has no base figures to keep.
  defp base_figures_for_total(%{data: %Order{base_currency: nil}} = changeset), do: changeset

  defp base_figures_for_total(%{data: order} = changeset) do
    total = Ecto.Changeset.get_field(changeset, :total)

    base_total =
      cond do
        in_base_currency?(changeset) -> total
        # Never known, so the rate may be a later guess: it stays unknown.
        is_nil(order.base_total) -> nil
        true -> at_stored_rate(total, order)
      end

    Ecto.Changeset.put_change(changeset, :base_total, base_total)
  end

  defp in_base_currency?(%{data: %Order{base_currency: base}} = changeset) do
    currency = Ecto.Changeset.get_field(changeset, :currency)

    is_binary(base) and is_binary(currency) and String.upcase(currency) == String.upcase(base)
  end

  defp at_stored_rate(%Decimal{} = total, %Order{exchange_rate: %Decimal{} = rate} = order) do
    if Decimal.compare(rate, 0) == :gt do
      places =
        case get_currency_by_code(order.base_currency) do
          %Currency{decimal_places: places} when is_integer(places) -> places
          _ -> 2
        end

      value = total |> Decimal.div(rate) |> Decimal.round(places)
      # `numeric(15,2)`: a tiny rate can take the figure past the column.
      if Decimal.compare(value, Decimal.new("1.0e13")) == :lt, do: value
    end
  end

  defp at_stored_rate(_total, _order), do: nil

  # Before any counter is touched. The same total written another way (25 for 25.00)
  # is no change, so saving the form with the amount untouched is not refused.
  defp ensure_amount_not_invoiced(%Ecto.Changeset{changes: changes, data: order}) do
    amount_changed? = Map.has_key?(changes, :total) or Map.has_key?(changes, :currency)

    if amount_changed? and open_invoices?(order.uuid),
      do: {:error, :order_amount_invoiced},
      else: :ok
  end

  # The stored order, locked, with the associations the caller's struct had
  # loaded. `nil` for a vanished order. An edit that names an `order_number` takes
  # the row `FOR UPDATE` straight away - that is what the write would take anyway,
  # as the number has a unique index. So does one that names the amount: that lock
  # conflicts with the `FOR KEY SHARE` of an invoice insert, whose invoice the check
  # for open invoices could not see until it commits. Any other edit takes `FOR NO
  # KEY UPDATE`, like `lock_order_row/1`. Either way before the number counter is
  # touched.
  defp lock_order(%Order{uuid: uuid} = order, attrs) do
    query = where(Order, [o], o.uuid == ^uuid)

    stored =
      if names_any?(attrs, [:order_number, :total, :currency]),
        do: query |> lock("FOR UPDATE") |> repo().one(),
        else: query |> lock("FOR NO KEY UPDATE") |> repo().one()

    case stored do
      nil ->
        nil

      locked ->
        Enum.reduce(Order.__schema__(:associations), locked, &carry_association(&1, &2, order))
    end
  end

  defp names_any?(attrs, keys) do
    Enum.any?(keys, &(Map.has_key?(attrs, &1) or Map.has_key?(attrs, Atom.to_string(&1))))
  end

  defp carry_association(name, locked, caller) do
    case Map.get(caller, name) do
      %Ecto.Association.NotLoaded{} -> locked
      loaded -> Map.put(locked, name, loaded)
    end
  end

  @doc """
  Confirms an order.

  Takes a row lock on the order for the duration of the call and checks the
  transition against the order's stored status, not the struct's, so call it
  inside your own transaction only if holding that lock until commit is fine.

  Returns `{:ok, order}`, or `{:error, changeset}` when the stored status does
  not allow the transition.
  """
  def confirm_order(%Order{} = order) do
    case confirm_order_transition(order) do
      {:ok, confirmed_order} ->
        Events.broadcast_order_confirmed(confirmed_order)
        {:ok, confirmed_order}

      error ->
        error
    end
  end

  defp confirm_order_transition(order) do
    transition_order(order, fn current ->
      current
      |> Order.status_changeset("confirmed")
      |> repo().update()
    end)
  end

  @doc """
  Marks an order as paid.

  ## Options

  - `:payment_method` - The payment method used (e.g., "bank", "stripe", "paypal")

  Takes a row lock on the order for the duration of the call and checks the
  transition against the order's stored status, not the struct's, so call it
  inside your own transaction only if holding that lock until commit is fine.

  Returns `{:ok, order}`, `{:error, :order_not_payable}` when the stored status
  is not `"confirmed"`, `{:error, :order_has_open_invoices}`, or `{:error, changeset}`.

  This records no payment, so it is for an order with no invoice waiting to be paid.
  With one, a draft, sent or overdue invoice that is not in the trash, it is refused:
  the invoice could still be paid, and the money would be missing from the ledger.
  `mark_invoice_paid/2` is the way to settle that order. The order is taken `FOR
  UPDATE`, so an invoice still being created is waited for and then counted.

  Enqueues the durable `:paid` event (`PhoenixKitBilling.OrderEvents`) in the same
  transaction.
  """
  def mark_order_paid(%Order{} = order, opts \\ []) do
    result =
      transition_order(order, &pay_uninvoiced_order(&1, opts), &lock_order_row_for_update/1)

    case result do
      {:ok, paid_order} ->
        Events.broadcast_order_paid(paid_order)
        {:ok, paid_order}

      error ->
        error
    end
  end

  defp pay_uninvoiced_order(current, opts) do
    if Order.payable?(current) and unsettled_invoices?(current.uuid),
      do: {:error, :order_has_open_invoices},
      else: pay_locked_order(current, opts)
  end

  # Not `open_invoices?/1`, which counts a paid invoice too: an order left unpaid by
  # its paid invoice is what this is the way out of.
  defp unsettled_invoices?(order_uuid) do
    repo().exists?(
      from(i in Invoice,
        where:
          i.order_uuid == ^order_uuid and i.status in ["draft", "sent", "overdue"] and
            is_nil(i.trashed_at)
      )
    )
  end

  defp pay_order(order, opts), do: transition_order(order, &pay_locked_order(&1, opts))

  defp pay_locked_order(current, opts) do
    if Order.payable?(current) do
      changeset = Order.status_changeset(current, "paid")

      changeset =
        case opts[:payment_method] do
          nil -> changeset
          pm -> Ecto.Changeset.put_change(changeset, :payment_method, pm)
        end

      changeset |> repo().update() |> enqueue_order_event(:paid)
    else
      {:error, :order_not_payable}
    end
  end

  # Inside the transition's transaction, so the event commits with the status or
  # not at all (see `OrderEvents`). A failed update enqueues nothing.
  defp enqueue_order_event({:ok, order} = result, event) do
    OrderEvents.enqueue(event, order)
    result
  end

  defp enqueue_order_event(error, _event), do: error

  @doc """
  Marks an order as refunded.

  Takes a row lock on the order for the duration of the call and checks the
  transition against the order's stored status, not the struct's, so call it
  inside your own transaction only if holding that lock until commit is fine.

  Returns `{:ok, order}`, `{:error, :order_not_refundable}` when the stored
  status is not `"paid"`, or `{:error, changeset}`.

  Enqueues the durable `:refunded` event (`PhoenixKitBilling.OrderEvents`) in the
  same transaction.
  """
  def mark_order_refunded(%Order{} = order) do
    case refund_order(order) do
      {:ok, refunded_order} ->
        Events.broadcast_order_refunded(refunded_order)
        {:ok, refunded_order}

      error ->
        error
    end
  end

  # The transition without the broadcast, for `record_refund/3`, which runs it
  # inside its transaction and sends the broadcast after the commit.
  defp refund_order(%Order{} = order) do
    transition_order(order, fn current ->
      if current.status == "paid" do
        current
        |> Order.status_changeset("refunded")
        |> repo().update()
        |> enqueue_order_event(:refunded)
      else
        {:error, :order_not_refundable}
      end
    end)
  end

  @doc """
  Cancels an order.

  A `reason` is appended to `internal_notes` as a line
  `"Cancelled <YYYY-MM-DD HH:MM UTC>: <reason>"`, after a blank line when there
  are notes already. `metadata["cancelled_from"]` always records the status the
  order had before the cancel, so an integration can tell an order cancelled
  straight from `"draft"` (never sent anywhere) from one cancelled after
  confirmation.

  ## Options

  - `:actor_uuid` - the user who cancels the order, kept in
    `metadata["cancelled_by_uuid"]`

  Takes a row lock on the order for the duration of the call and checks the
  transition against the order's stored status, not the struct's, so call it
  inside your own transaction only if holding that lock until commit is fine.
  The notes and metadata it appends to are the stored ones too.

  Returns `{:ok, order}`, `{:error, :order_not_cancellable}` when the stored
  status is not `"draft"`, `"pending"` or `"confirmed"`, or `{:error, changeset}`.

  Enqueues the durable `:cancelled` event (`PhoenixKitBilling.OrderEvents`) in the
  same transaction.
  """
  def cancel_order(%Order{} = order, reason \\ nil, opts \\ []) do
    result =
      transition_order(order, fn current ->
        if Order.cancellable?(current) do
          current
          |> Order.cancel_changeset(opts[:actor_uuid])
          |> put_reason_note("Cancelled", current.internal_notes, normalize_reason(reason))
          |> repo().update()
          |> enqueue_order_event(:cancelled)
        else
          {:error, :order_not_cancellable}
        end
      end)

    case result do
      {:ok, cancelled_order} ->
        Events.broadcast_order_cancelled(cancelled_order)
        {:ok, cancelled_order}

      error ->
        error
    end
  end

  @doc """
  Reinstates a cancelled order: takes it back to the status it was cancelled
  from (`metadata["cancelled_from"]`; `"pending"` for an order cancelled before
  billing kept that trail - see `Order.reinstated_status/1`) and clears
  `cancelled_at`. `refunded` is final and is not reinstated.

  The trail goes into `metadata["reinstated"]` as `"status"`, `"reason"`
  (trimmed and cut like the `cancel_order/3` reason, `nil` when blank),
  `"by_uuid"` and `"at"`; the cancellation's own trail is kept. A reason is also
  appended to `internal_notes` as a line `"Reinstated <YYYY-MM-DD HH:MM UTC>:
  <reason>"`, after a blank line when there are notes already - what was there
  is never replaced. The revision moves on, so an external system takes the
  order again.

  An invoice of the order may have been paid while the order was cancelled
  (paying it does not move a cancelled order). Then the order does not stay at
  the status it went back to: it is confirmed (when it went back to `"draft"` or
  `"pending"`) and marked paid, in the same transaction, as a payment of the
  invoice would have done. A payment of the invoice that runs at the same time
  waits for the order row and sees the reinstated order, so the order is paid
  whichever commits first. A full refund of it that commits first voids the
  invoice, and the reinstate then puts the order back to the status it was
  cancelled from, unpaid; one that waits for the reinstate refunds the order it
  reinstated.

  ## Options

  - `:actor_uuid` - the user who reinstates the order, kept in
    `metadata["reinstated"]["by_uuid"]`. Leave it out when the system does it
    (an integration that undoes a cancellation an external system refused).

  Takes a row lock on the order for the duration of the call and decides on
  the stored row, not the struct's, so of two concurrent calls one reinstates
  and the other is refused. Call it inside your own transaction only if
  holding that lock until commit is fine; the broadcasts go out when the call
  returns, before your transaction commits. An order in the trash is refused:
  restore it with `restore_order/2` first.

  Returns `{:ok, order}` (the order as it ends up), `{:error,
  :order_not_reinstatable}` when the stored status is not `"cancelled"`,
  `{:error, :order_trashed}`, `{:error, :not_found}` for a missing order, or
  `{:error, changeset}`. Refusals are returned,
  not rolled back. The durable `:reinstated` event
  (`PhoenixKitBilling.OrderEvents`) is enqueued in the same transaction, and
  `:paid` after it when a paid invoice settled the order. On success an
  `:order_reinstated` event is broadcast, then `:order_confirmed` and
  `:order_paid` when a paid invoice settled the order.
  """
  def reinstate_order(%Order{} = order, reason \\ nil, opts \\ []) do
    reason = normalize_reason(reason)

    result =
      unwrap_transaction(fn ->
        with {:ok, reinstated} <- reinstate_order_transition(order, reason, opts) do
          {:ok, {reinstated, settle_reinstated_order(reinstated)}}
        end
      end)

    case result do
      {:ok, {reinstated, broadcasts}} ->
        Events.broadcast_order_reinstated(reinstated)
        Enum.each(broadcasts, fn {fun, arg} -> apply(Events, fun, [arg]) end)

        {:ok, settled_order(broadcasts, reinstated)}

      error ->
        error
    end
  end

  defp reinstate_order_transition(order, reason, opts) do
    case lock_order_with_profile(order.uuid) do
      nil ->
        {:error, :not_found}

      %Order{trashed_at: at} when not is_nil(at) ->
        {:error, :order_trashed}

      %Order{status: "cancelled"} = current ->
        current
        |> Order.reinstate_changeset(opts[:actor_uuid], reason)
        |> put_reason_note("Reinstated", current.internal_notes, reason)
        |> repo().update()
        |> enqueue_order_event(:reinstated)

      %Order{} ->
        {:error, :order_not_reinstatable}
    end
  end

  # Inside reinstate_order/3's transaction, with the order row locked: an
  # invoice paid while the order was cancelled settles it now, the way a payment
  # of it would have. Returns the broadcasts to send after the commit.
  #
  # The invoice is read, not locked (the order row is held, and the lock order
  # takes an invoice row before its order's). A payment that commits meanwhile
  # is not missed: paying an invoice reads its order's status under the order
  # row lock (`maybe_mark_linked_order_paid/1`), so it waits for this
  # transaction and then pays the order it reinstated; one that committed
  # before is seen here.
  defp settle_reinstated_order(%Order{uuid: uuid}) do
    paid_invoice =
      from(i in Invoice,
        where: i.order_uuid == ^uuid and i.status == "paid" and is_nil(i.trashed_at),
        order_by: [asc: i.paid_at],
        limit: 1
      )
      |> repo().one()

    if paid_invoice, do: maybe_mark_linked_order_paid(paid_invoice), else: []
  end

  # The order as the reinstate left it: paid, else confirmed, else as it was
  # reinstated - found by its broadcast, not by where that sits in the list.
  defp settled_order(broadcasts, reinstated) do
    Enum.find_value(broadcasts, fn
      {:broadcast_order_paid, paid} -> paid
      _other -> nil
    end) ||
      Enum.find_value(broadcasts, fn
        {:broadcast_order_confirmed, confirmed} -> confirmed
        _other -> nil
      end) || reinstated
  end

  defp put_reason_note(changeset, _label, _notes, nil), do: changeset

  defp put_reason_note(changeset, label, notes, reason) do
    line = "#{label} #{Calendar.strftime(UtilsDate.utc_now(), "%Y-%m-%d %H:%M UTC")}: #{reason}"

    note =
      case notes do
        blank when blank in [nil, ""] -> line
        existing -> existing <> "\n\n" <> line
      end

    Ecto.Changeset.put_change(changeset, :internal_notes, note)
  end

  # Runs a status transition against the order's CURRENT status. The guards
  # (`Order.payable?/1`, `Order.cancellable?/1`) and `Order.status_changeset/2`
  # read `status` off the struct they are handed, and the UPDATE filters on
  # the primary key only - so a struct read before another caller moved the
  # order would pass its check and overwrite that transition (a payment and a
  # cancellation both succeeding, the order ending `cancelled` with `paid_at`
  # set). The row is locked and its status re-read inside the transaction, and
  # `fun` gets the caller's struct with that status, so check and write are
  # one step. Same pattern as `lock_invoice_for_update/1`. The `internal_notes`
  # and `metadata` it hands over are the stored ones as well: a transition that
  # appends to them (`cancel_order/3`) must not append to what the caller read
  # minutes ago and so drop what was written since. So is `user_uuid`: it picks
  # the per-user topic the broadcast that follows goes to.
  #
  # Refusals are RETURNED, not rolled back: this runs inside the invoice-paid
  # transaction too (`maybe_mark_linked_order_paid/1`), where a rollback would
  # abort the whole settlement.
  #
  # An order in the trash changes in no way: that is read off the locked row as
  # well, and refused with `:order_trashed` before `fun` runs.
  defp transition_order(%Order{} = order, fun, lock_row \\ &lock_order_row/1)
       when is_function(fun, 1) do
    unwrap_transaction(fn ->
      current = order |> Map.merge(lock_row.(order)) |> refresh_buyer(order)

      if Order.trashed?(current), do: {:error, :order_trashed}, else: fun.(current)
    end)
  end

  # The buyer may have changed since the caller read the order. A loaded `user`
  # follows the stored `user_uuid`, so the two never name different people.
  defp refresh_buyer(%Order{user_uuid: same} = current, %Order{user_uuid: same}), do: current
  defp refresh_buyer(current, %Order{user: %Ecto.Association.NotLoaded{}}), do: current
  defp refresh_buyer(current, _caller), do: repo().preload(current, :user, force: true)

  # SELECT status, user_uuid, internal_notes, metadata, cancelled_at, trashed_at
  # ... FOR NO KEY UPDATE. That lock queues transitions behind each other (it
  # conflicts with itself and with the UPDATE that follows) but not with the FOR KEY SHARE
  # an invoice insert takes on the order through its foreign key. A row that has
  # vanished keeps the caller's values, so the UPDATE that follows fails the way
  # it always did.
  defp lock_order_row(%Order{uuid: uuid}) do
    uuid |> order_row() |> lock("FOR NO KEY UPDATE") |> repo().one() |> Kernel.||(%{})
  end

  # Conflicts with that FOR KEY SHARE, so it waits for an invoice in flight.
  defp lock_order_row_for_update(%Order{uuid: uuid}) do
    uuid |> order_row() |> lock("FOR UPDATE") |> repo().one() |> Kernel.||(%{})
  end

  defp order_row(uuid) do
    Order
    |> where([o], o.uuid == ^uuid)
    |> select(
      [o],
      map(o, [:status, :user_uuid, :internal_notes, :metadata, :cancelled_at, :trashed_at])
    )
  end

  @doc """
  Deletes an order (only drafts that have no invoice).

  The foreign key from an invoice to its order is `ON DELETE SET NULL`, so
  deleting the order would silently detach any invoice - even a void one -
  and lose what ties it to the order. An order with an invoice is refused.

  Takes a row lock on the order and checks the status against the stored row,
  not the struct's.

  Returns `{:ok, order}`, `{:error, :can_only_delete_drafts}`,
  `{:error, :order_has_invoices}`, `{:error, :order_trashed}` for an order in
  the trash, `{:error, :not_found}` when the order is gone, or
  `{:error, changeset}`. Refusals are returned, not rolled back, so a
  transaction of the caller's stays usable.
  """
  def delete_order(%Order{trashed_at: %DateTime{}}), do: {:error, :order_trashed}

  def delete_order(%Order{status: "draft", uuid: uuid} = order) do
    unwrap_transaction(fn ->
      # FOR UPDATE conflicts with the FOR KEY SHARE an invoice insert takes on
      # the order, so an invoice created while this runs either is seen below
      # or waits and then fails its foreign key - it is never detached. The
      # status is the stored one: the struct may be from before a confirmation.
      case Order |> where([o], o.uuid == ^uuid) |> lock("FOR UPDATE") |> repo().one() do
        nil -> {:error, :not_found}
        %Order{trashed_at: %DateTime{}} -> {:error, :order_trashed}
        %Order{status: "draft"} -> delete_draft_without_invoices(order)
        %Order{} -> {:error, :can_only_delete_drafts}
      end
    end)
  end

  def delete_order(_order), do: {:error, :can_only_delete_drafts}

  # Inside delete_order/1's transaction, with the order row locked.
  defp delete_draft_without_invoices(%Order{uuid: uuid} = order) do
    if repo().exists?(from(i in Invoice, where: i.order_uuid == ^uuid)) do
      {:error, :order_has_invoices}
    else
      repo().delete(order)
    end
  end

  @doc """
  Moves an order to the trash.

  Only a `draft` or `cancelled` order goes there, and only while none of its
  invoices is open - an invoice that is neither void nor in the trash. The status
  does not change, nothing is emailed, and nothing is deleted: `restore_order/2`
  brings it back. `updated_at` is not touched, but the revision moves (see
  `Order`'s moduledoc), and so it does on `restore_order/2`.

  ## Options

  - `:actor_uuid` - the user who does it, kept in `trashed_by_uuid`
  - `:reason` - why, optional. Cut like the `cancel_order/3` reason, and appended
    to `internal_notes` (the stored ones) as a line
    `"Trashed <YYYY-MM-DD HH:MM UTC>: <reason>"`, after a blank line when there
    are notes already, in the same write as the trash fields. Without one, or
    with a blank one, the notes are not touched.

  Takes a row lock on the order and decides on the stored row, not the struct's:
  the order may have been confirmed, or been given an invoice, since it was read.
  The lock also keeps an invoice from being created for the order while this
  runs.

  Returns `{:ok, order}` (without the preloads of the struct passed in),
  `{:error, :order_not_trashable}` (status other than `draft` or `cancelled`),
  `{:error, :order_has_open_invoices}`, `{:error, :already_trashed}` or
  `{:error, :not_found}` when the order is gone. Refusals are returned, not
  rolled back, so a transaction of the caller's stays usable. On success an
  `:order_trashed` event is broadcast (after the transaction, unless it is the
  caller's); the other order events are not.
  """
  def trash_order(%Order{uuid: uuid}, opts \\ []) do
    result =
      unwrap_transaction(fn ->
        # FOR UPDATE conflicts with the FOR KEY SHARE an invoice insert takes on
        # the order, so an invoice created while this runs is either seen below
        # or waits and then finds the order in the trash.
        case lock_order_for_update(uuid) do
          nil -> {:error, :not_found}
          %Order{} = locked -> trash_locked_order(locked, opts)
        end
      end)

    case result do
      {:ok, trashed} ->
        Events.broadcast_order_trashed(trashed)
        {:ok, trashed}

      error ->
        error
    end
  end

  defp trash_locked_order(locked, opts) do
    cond do
      Order.trashed?(locked) ->
        {:error, :already_trashed}

      not Order.trashable?(locked) ->
        {:error, :order_not_trashable}

      open_invoices?(locked.uuid) ->
        {:error, :order_has_open_invoices}

      true ->
        locked
        |> Order.trash_changeset(opts[:actor_uuid])
        |> put_reason_note("Trashed", locked.internal_notes, normalize_reason(opts[:reason]))
        |> repo().update()
    end
  end

  # An invoice counts against its order until it is void or in the trash.
  defp open_invoices?(order_uuid) do
    repo().exists?(
      from(i in Invoice,
        where: i.order_uuid == ^order_uuid and i.status != "void" and is_nil(i.trashed_at)
      )
    )
  end

  @doc """
  Takes an order out of the trash. Its revision moves on, as it does when it
  goes there (see `Order`'s moduledoc), and nothing else about it changes: not
  the status, not `updated_at`.

  Takes a row lock on the order and decides on the stored row. The options are
  accepted for symmetry with `trash_order/2` and not used.

  Returns `{:ok, order}` (without the preloads of the struct passed in),
  `{:error, :not_trashed}` or `{:error, :not_found}` when the order is gone.
  Refusals are returned, not rolled back. On success an `:order_restored` event
  is broadcast.
  """
  def restore_order(%Order{uuid: uuid}, _opts \\ []) do
    result =
      unwrap_transaction(fn ->
        case lock_order_for_update(uuid) do
          nil ->
            {:error, :not_found}

          %Order{} = locked ->
            if Order.trashed?(locked),
              do: locked |> Order.restore_changeset() |> repo().update(),
              else: {:error, :not_trashed}
        end
      end)

    case result do
      {:ok, restored} ->
        Events.broadcast_order_restored(restored)
        {:ok, restored}

      error ->
        error
    end
  end

  defp lock_order_for_update(uuid) do
    Order |> where([o], o.uuid == ^uuid) |> lock("FOR UPDATE") |> repo().one()
  end

  @doc """
  Gives an order that has no user to `user_or_uuid`, whatever its status: a
  guest order whose buyer proved who they are, or one an operator hands to a
  customer. `update_order/2` does this only while the order is a `draft` or
  `pending` one.

  In one transaction:

  - the order gets the user, its `updated_at` and revision move on;
  - its invoices without a user get it, void and trashed ones included (a
    restored invoice then has its owner);
  - the payments and refunds without a user on the invoices that are now the
    user's get it too. A row that names the admin who recorded it keeps that
    name.

  The user must be an active account that is not an API-only service account; a
  managed organization is fine.

  Nothing else changes: not the status, the lines, the amounts, the billing
  snapshot or the billing profile. No email goes out and no durable
  `PhoenixKitBilling.OrderEvents` event is enqueued.

  An order that already has this user is not changed again (no new revision, no
  broadcast), but invoices and payments of it that still have no user are
  given to them, so a call can be repeated until it succeeds. That is how an
  invoice gets the user when it was moved onto the order afterwards
  (`update_invoice/2`) or created for it with no user (`create_invoice/2`);
  `create_invoice_from_order/2` gives its invoice the order's user itself. An
  order that has another user is refused; there is no way here to take an order
  away from one.

  ## Options

  - `:actor_uuid`, `:actor_role` - who does it, for the activity log (leave them
    out when the system does it)
  - `:metadata` - keys to merge into the order's `metadata` in the same write
    (a `nil` value removes the key), for a caller that keeps its own marks on
    the order. Billing's own keys are ignored. It is applied only by the call
    that gives the order its user.

  ## Locks

  The order's invoices by uuid, then the order (`FOR UPDATE`, which waits out an
  invoice being created for it), as paying and refunding take them; see "Lock
  order" in `PhoenixKitBilling.Migrations`. Call it outside a transaction, or in
  one that holds no counter and no order row; locks the caller took in
  invoice-then-order order are fine.

  In a caller's transaction `:order_updated` goes out when the call returns,
  before the commit, so a subscriber should use the order in the message: reading
  it back may still find the old row. The activity entry is written inside that
  transaction (and goes with it on a rollback), but what core announces for it
  goes out before the commit too.

  A user deleted while the call runs, after it looked them up, makes it return
  `{:error, changeset}` ("does not exist" on `user_uuid`) with nothing written;
  a transaction of the caller's stays usable.

  Returns `{:ok, order}` (with `billing_profile` preloaded, no other
  association) or:

  - `{:error, :not_found}` - no such order
  - `{:error, :user_not_found}` - no such user
  - `{:error, :user_not_assignable}` - an inactive or API-only account
  - `{:error, :order_trashed}` - restore it first
  - `{:error, :already_assigned}` - it has another user
  - `{:error, :invoices_busy}` - an invoice created for the order during the
    call is in use; nothing was written, so call again (inside a transaction of
    yours: after it ends)
  - `{:error, changeset}`

  Refusals are returned, not rolled back. A call that changed something writes
  a `billing.order_user_assigned` activity entry (uuids, the order number,
  status and counts only) and, when the order itself changed, broadcasts
  `:order_updated`.
  """
  @spec assign_order_user(Order.t() | String.t(), String.t() | map(), keyword()) ::
          {:ok, Order.t()}
          | {:error,
             :not_found
             | :user_not_found
             | :user_not_assignable
             | :order_trashed
             | :already_assigned
             | :invoices_busy
             | Ecto.Changeset.t()}
  def assign_order_user(order_or_uuid, user_or_uuid, opts \\ []) do
    with {:ok, order_uuid} <- order_uuid_to_assign(order_or_uuid),
         {:ok, user_uuid} <- assignable_user_uuid(user_or_uuid) do
      fn -> assign_locked_order(order_uuid, user_uuid, opts) end
      |> unwrap_transaction()
      |> announce_assignment(user_uuid, opts)
    end
  end

  defp order_uuid_to_assign(%Order{uuid: uuid}), do: order_uuid_to_assign(uuid)

  defp order_uuid_to_assign(uuid) do
    if UUIDUtils.valid?(uuid), do: {:ok, uuid}, else: {:error, :not_found}
  end

  # `get_user/1` answers nil for a string that is no uuid.
  defp assignable_user_uuid(user_or_uuid) do
    with uuid when is_binary(uuid) <- extract_user_uuid(user_or_uuid),
         %{} = user <- Auth.get_user(uuid) do
      if assignable_user?(user), do: {:ok, user.uuid}, else: {:error, :user_not_assignable}
    else
      _ -> {:error, :user_not_found}
    end
  end

  # Who `assign_order_user/3` takes, and so whom the admin picker offers.
  @doc false
  def assignable_user?(%{api_only: false, is_active: true}), do: true
  def assignable_user?(_user), do: false

  # Inside assign_order_user/3's transaction. Invoices first, then the order:
  # the order paying and refunding take them in.
  defp assign_locked_order(order_uuid, user_uuid, opts) do
    held = lock_order_invoices(order_uuid)

    case lock_order_for_update(order_uuid) do
      nil ->
        {:error, :not_found}

      %Order{trashed_at: %DateTime{}} ->
        {:error, :order_trashed}

      %Order{user_uuid: owner} when owner not in [nil, user_uuid] ->
        {:error, :already_assigned}

      %Order{} = locked ->
        with {:ok, invoice_uuids} <- lock_later_invoices(order_uuid, held),
             {:ok, order, assigned?} <- put_order_user(locked, user_uuid, opts) do
          {invoices, transactions} = put_ledger_user(invoice_uuids, user_uuid)

          {:ok,
           %{
             order: repo().preload(order, :billing_profile),
             assigned?: assigned?,
             invoices: invoices,
             transactions: transactions
           }}
        end
    end
  end

  defp lock_order_invoices(order_uuid) do
    order_uuid
    |> order_invoice_uuids()
    |> order_by([i], i.uuid)
    |> lock("FOR UPDATE")
    |> repo().all()
  end

  # An invoice created between the lock above and the order's is not held yet.
  # With the order locked `FOR UPDATE` no more can appear, so this is all of
  # them. They are not waited for: whoever holds one may be waiting for the
  # order row (a payment does), and waiting back would deadlock.
  # One moved to another order in between is not taken, and counts as busy.
  defp lock_later_invoices(order_uuid, held) do
    later = repo().all(order_invoice_uuids(order_uuid)) -- held

    taken =
      Invoice
      |> where([i], i.uuid in ^later and i.order_uuid == ^order_uuid)
      |> order_by([i], i.uuid)
      |> select([i], i.uuid)
      |> lock("FOR UPDATE SKIP LOCKED")
      |> repo().all()

    if length(taken) == length(later),
      do: {:ok, held ++ taken},
      else: {:error, :invoices_busy}
  end

  defp order_invoice_uuids(order_uuid) do
    from(i in Invoice, where: i.order_uuid == ^order_uuid, select: i.uuid)
  end

  defp put_order_user(%Order{user_uuid: nil} = locked, user_uuid, opts) do
    locked
    |> Order.assign_user_changeset(user_uuid, opts[:metadata] || %{})
    # A savepoint: a failed write (the user deleted meanwhile) leaves this
    # transaction, and a caller's, usable, so the changeset is a value.
    |> repo().update(mode: :savepoint)
    |> case do
      {:ok, order} -> {:ok, order, true}
      error -> error
    end
  end

  defp put_order_user(locked, _user_uuid, _opts), do: {:ok, locked, false}

  # The invoices without a user, then the userless rows of every invoice of the
  # order that is now this user's (one of another user's is left alone).
  defp put_ledger_user(invoice_uuids, user_uuid) do
    changes = [user_uuid: user_uuid, updated_at: UtilsDate.utc_now()]

    {invoices, _} =
      Invoice
      |> where([i], i.uuid in ^invoice_uuids and is_nil(i.user_uuid))
      |> repo().update_all(set: changes)

    theirs =
      from(i in Invoice,
        where: i.uuid in ^invoice_uuids and i.user_uuid == ^user_uuid,
        select: i.uuid
      )

    {transactions, _} =
      Transaction
      |> where([t], is_nil(t.user_uuid) and t.invoice_uuid in subquery(theirs))
      |> repo().update_all(set: changes)

    {invoices, transactions}
  end

  defp announce_assignment({:ok, %{order: order} = result}, user_uuid, opts) do
    if result.assigned?, do: Events.broadcast_order_updated(order)

    if result.assigned? or result.invoices + result.transactions > 0 do
      log_order_assignment(result, user_uuid, opts)
    end

    {:ok, order}
  end

  defp announce_assignment(error, _user_uuid, _opts), do: error

  # Logged here, not by the caller as other actions are: a host's sign-in code
  # or a worker calls this with no LiveView in between. No `target_uuid`: core
  # would notify that user of an audit row.
  defp log_order_assignment(%{order: order} = result, user_uuid, opts) do
    actor_uuid = opts[:actor_uuid]

    Activity.log("billing.order_user_assigned",
      actor_uuid: actor_uuid,
      actor_role: opts[:actor_role],
      mode: if(actor_uuid, do: "manual", else: "auto"),
      resource_type: "order",
      resource_uuid: order.uuid,
      metadata: %{
        "order_number" => order.order_number,
        "status" => order.status,
        "user_uuid" => user_uuid,
        "invoices" => result.invoices,
        "transactions" => result.transactions
      }
    )
  end

  @order_sync_types %{
    state: :string,
    revision: :integer,
    external_id: :string,
    external_number: :string,
    external_status: :string,
    error: :string
  }

  @doc """
  Records an external system's mark on an order, in any status.

  Writes only `metadata["sync"]`: the status, the amounts, `updated_at` and
  `metadata["revision"]` are not touched, and no order event is broadcast, so
  the mark does not make the order look changed. The row is locked while the
  mark is checked and written.

  `order` is an `Order` or its uuid. `attrs` takes (atom or string keys):

    * `:state` (required) - `"synced"` or `"failed"`
    * `:revision` (required) - the revision of the order the external system
      took (see `PhoenixKitBilling.Order.revision/1`). When it is no longer the
      order's current revision, nothing is written and `{:error, :stale_revision}`
      comes back: the order changed after it was read. A mark with no revision
      could land on a revision the external system never saw, so it is refused
      as invalid.
    * `:external_id`, `:external_number`, `:external_status` - what the external
      system calls the order. A key left out keeps the stored value, so a
      `"failed"` mark on an order taken earlier does not forget its id.
    * `:error` - why the external system refused it; kept only with `"failed"`.

  A mark belongs to the revision it was written for: once the order changes,
  `PhoenixKitBilling.Order.sync/1` reports it as `"pending"` again.

  Returns `{:ok, order}`, `{:error, :not_found}`, `{:error, :stale_revision}`
  or `{:error, changeset}` for invalid `attrs`. Repeating a call with the same
  `attrs` leaves the stored mark as it is.
  """
  @spec put_order_sync(Order.t() | String.t(), map()) ::
          {:ok, Order.t()} | {:error, :not_found | :stale_revision | Ecto.Changeset.t()}
  def put_order_sync(%Order{uuid: uuid}, attrs), do: put_order_sync(uuid, attrs)

  def put_order_sync(uuid, attrs) when is_binary(uuid) and is_map(attrs) do
    with {:ok, params} <- order_sync_params(attrs),
         true <- UUIDUtils.valid?(uuid) || {:error, :not_found} do
      repo().transaction(fn ->
        case write_order_sync(uuid, params) do
          :ok -> get_order(uuid)
          {:error, reason} -> repo().rollback(reason)
        end
      end)
    end
  end

  defp order_sync_params(attrs) do
    changeset =
      {%{}, @order_sync_types}
      |> Ecto.Changeset.cast(
        Map.new(attrs, fn {k, v} -> {to_string(k), v} end),
        Map.keys(@order_sync_types)
      )
      |> Ecto.Changeset.validate_required([:state, :revision])
      |> Ecto.Changeset.validate_inclusion(:state, ~w(synced failed))
      |> Ecto.Changeset.validate_number(:revision, greater_than: 0)
      |> Ecto.Changeset.validate_length(:external_id, max: 255)
      |> Ecto.Changeset.validate_length(:external_number, max: 255)
      |> Ecto.Changeset.validate_length(:external_status, max: 255)
      |> Ecto.Changeset.validate_length(:error, max: 2000)

    if changeset.valid?,
      do: {:ok, Ecto.Changeset.apply_changes(changeset)},
      else: {:error, changeset}
  end

  defp write_order_sync(uuid, params) do
    # NO KEY UPDATE, like `lock_order_row/1`: it queues behind every other
    # writer of the row but not behind the FOR KEY SHARE an invoice insert
    # takes on it through its foreign key.
    order = Order |> where([o], o.uuid == ^uuid) |> lock("FOR NO KEY UPDATE") |> repo().one()
    current = order && Order.revision(order)

    cond do
      is_nil(order) ->
        {:error, :not_found}

      params.revision != current ->
        {:error, :stale_revision}

      true ->
        sync = order_sync_mark(order.metadata["sync"], params)

        {1, _} =
          Order
          |> where([o], o.uuid == ^uuid)
          |> update([o],
            set: [
              metadata:
                fragment(
                  "jsonb_set(coalesce(?, '{}'::jsonb), '{sync}', ?, true)",
                  o.metadata,
                  type(^sync, :map)
                )
            ]
          )
          |> repo().update_all([])

        :ok
    end
  end

  defp order_sync_mark(stored, params) do
    stored = if is_map(stored), do: stored, else: %{}

    given =
      for key <- [:external_id, :external_number, :external_status],
          value = params[key],
          into: %{},
          do: {Atom.to_string(key), value}

    mark =
      stored
      |> Map.take(["external_id", "external_number", "external_status", "synced_at"])
      |> Map.merge(given)
      |> Map.merge(%{"state" => params.state, "revision" => params.revision})
      |> put_order_sync_error(params)

    cond do
      Map.reject(mark, &nil_value?/1) == Map.reject(stored, &nil_value?/1) -> stored
      params.state == "synced" -> Map.put(mark, "synced_at", now_iso())
      true -> mark
    end
  end

  defp put_order_sync_error(mark, %{state: "failed", error: error}) when is_binary(error),
    do: Map.put(mark, "error", error)

  defp put_order_sync_error(mark, _params), do: mark

  defp nil_value?({_key, value}), do: is_nil(value)

  defp now_iso, do: DateTime.to_iso8601(UtilsDate.utc_now())

  # -- the trash ---------------------------------------------------------------

  # What a listing does with the trash: `trashed: :only | :include` in its
  # filters or options, anything else (or nothing) leaves the trash out.
  defp trashed_option(opts) do
    Enum.find_value(opts, :exclude, fn
      {:trashed, mode} when mode in [:only, :include] -> mode
      _ -> nil
    end)
  end

  defp scope_trashed(query, :only), do: where(query, [r], not is_nil(r.trashed_at))
  defp scope_trashed(query, :include), do: query
  defp scope_trashed(query, _exclude), do: not_trashed(query)

  # Leaves the trash out of a query over orders or invoices.
  defp not_trashed(query), do: where(query, [r], is_nil(r.trashed_at))

  # Newest first; in the trash, the one trashed last first.
  defp order_listing(query, :only),
    do: order_by(query, [r], desc: r.trashed_at, desc: r.inserted_at)

  defp order_listing(query, _trashed), do: order_by(query, [r], desc: r.inserted_at)

  # The invoices of an order that a customer may see: not the ones in the trash.
  defp without_trashed_invoices(preloads) do
    preloads
    |> List.wrap()
    |> Enum.map(fn
      :invoices -> {:invoices, not_trashed(Invoice)}
      {:invoices, %Ecto.Query{}} = preload -> preload
      {:invoices, {%Ecto.Query{}, _nested}} = preload -> preload
      {:invoices, fun} = preload when is_function(fun) -> preload
      {:invoices, nested} -> {:invoices, {not_trashed(Invoice), nested}}
      other -> other
    end)
  end

  defp apply_order_filters(query, filters) do
    query = scope_trashed(query, trashed_option(filters))

    Enum.reduce(filters, query, fn
      {:status, status}, q when is_binary(status) ->
        where(q, [o], o.status == ^status)

      {:statuses, statuses}, q when is_list(statuses) ->
        where(q, [o], o.status in ^statuses)

      {:from_date, date}, q ->
        where(q, [o], o.inserted_at >= ^date)

      {:to_date, date}, q ->
        where(q, [o], o.inserted_at <= ^date)

      _, q ->
        q
    end)
  end

  defp maybe_set_default_currency(attrs) do
    # Check both atom and string keys
    if Map.has_key?(attrs, :currency) || Map.has_key?(attrs, "currency") do
      attrs
    else
      # §3.3: base = is_default row. No literal fallback: an order created
      # with no default currency configured at all should fail its
      # changeset loudly (currency is required, §7.3), not silently land
      # on a made-up code.
      Map.put(attrs, "currency", base_currency_code())
    end
  end

  defp maybe_set_billing_snapshot(attrs) do
    # Check both atom and string keys
    profile_uuid = Map.get(attrs, :billing_profile_uuid) || Map.get(attrs, "billing_profile_uuid")

    case profile_uuid do
      nil ->
        attrs

      "" ->
        attrs

      uuid ->
        # NON-raising: this runs inside create_order/2, itself inside the
        # shop's conversion transaction. A raise here escapes the caller's
        # `with`/`else` (exceptions are not matched by else), propagates out
        # of the transaction and takes the checkout LiveView down - a
        # disconnect on the money path rather than a handled error. The
        # window is small (an admin deleting a profile between the shop's
        # ownership check and this lookup) but the failure mode is the worst
        # kind.
        case get_billing_profile(uuid) do
          nil ->
            {:error, :billing_profile_not_found}

          profile ->
            attrs
            |> Map.put("billing_snapshot", BillingProfile.to_snapshot(profile))
            |> Map.put("billing_profile_uuid", profile.uuid)
        end
    end
  end

  # Updates billing_snapshot if billing_profile_uuid changed or snapshot is empty
  defp maybe_update_billing_snapshot(%Order{} = order, attrs) do
    new_profile_uuid =
      Map.get(attrs, :billing_profile_uuid) || Map.get(attrs, "billing_profile_uuid")

    cond do
      # No billing_profile_uuid in attrs - no change
      is_nil(new_profile_uuid) ->
        attrs

      # Empty string means clearing the profile
      new_profile_uuid == "" ->
        attrs
        |> Map.put("billing_snapshot", %{})
        |> Map.put("billing_profile_uuid", nil)

      # Profile UUID present - update snapshot if changed or empty
      true ->
        profile = get_billing_profile(new_profile_uuid)

        snapshot_empty? = is_nil(order.billing_snapshot) || order.billing_snapshot == %{}

        cond do
          # The profile vanished between the caller reading it and this
          # lookup - leave the attrs alone rather than raising out of the
          # caller's transaction.
          is_nil(profile) ->
            attrs

          # An empty snapshot is always filled: there is no history to
          # protect, and rendering nothing is worse than rendering the
          # profile.
          snapshot_empty? ->
            put_snapshot(attrs, profile)

          profile.uuid != order.billing_profile_uuid and snapshot_refreshable?(order) ->
            put_snapshot(attrs, profile)

          true ->
            # Frozen: keep the address the order was billed to, and do not
            # let a later profile switch rewrite it.
            Map.delete(attrs, "billing_snapshot")
        end
    end
  end

  defp put_snapshot(attrs, profile) do
    attrs
    |> Map.put("billing_snapshot", BillingProfile.to_snapshot(profile))
    |> Map.put("billing_profile_uuid", profile.uuid)
  end

  @doc """
  Whether an order's billing snapshot may still be refreshed from the live
  profile.

  The snapshot is the record of who an order was billed to, so rewriting it
  after the fact makes history mutable. The line is drawn at money changing
  hands:

    * `"draft"` / `"pending"` — refreshable
    * `"confirmed"` / `"paid"` / `"refunded"` / `"cancelled"` — frozen

  Operators who want the stricter or looser rule set
  `billing_snapshot_policy` to `"never"` (freeze from creation) or
  `"always"` (the pre-2026-08 behaviour, refresh whenever the order's profile
  changes). Fails closed to the default on a settings-layer error.

  > #### Scope {: .info}
  >
  > This governs a **profile SWITCH** — the order pointing at a different
  > billing profile than before. Editing the fields of the profile an order
  > already points at never refreshes the snapshot, at any status or policy;
  > `maybe_update_billing_snapshot/2` only reconsiders when the incoming
  > `billing_profile_uuid` differs (or the snapshot is empty). Refreshing on
  > in-place profile edits would need the snapshot compared field by field,
  > which is not implemented.
  """
  def snapshot_refreshable?(%Order{status: status}) do
    case snapshot_policy() do
      "never" -> false
      "always" -> true
      _pending_only -> status in ["draft", "pending"]
    end
  end

  @doc "The configured snapshot-refresh policy: pending_only | never | always."
  def snapshot_policy do
    case PhoenixKit.Settings.get_setting_cached("billing_snapshot_policy", "pending_only") do
      value when value in ["pending_only", "never", "always"] -> value
      _ -> "pending_only"
    end
  rescue
    _ -> "pending_only"
  end

  # ============================================
  # INVOICES
  # ============================================

  @doc """
  Lists all invoices with optional filters.

  Invoices in the trash are left out. `trashed: :only` lists just the trash,
  `trashed: :include` both.
  """
  def list_invoices(filters \\ %{}) do
    Invoice
    |> apply_invoice_filters(filters)
    |> order_by([i], desc: i.inserted_at)
    |> preload([:order])
    |> repo().all()
  end

  @doc """
  Lists invoices for a specific user.

  Accepts the shared invoice filters, including `:limit` for callers that
  only need the most recent few (rollup panels) and must not pull a
  long-standing customer's entire invoice history into memory. Invoices in the
  trash are left out unless `trashed: :include` or `trashed: :only` says
  otherwise.
  """
  def list_user_invoices(user_uuid, filters \\ %{}) do
    user_uuid = extract_user_uuid(user_uuid)

    Invoice
    |> where([i], i.user_uuid == ^user_uuid)
    |> apply_invoice_filters(filters)
    |> order_by([i], desc: i.inserted_at)
    |> repo().all()
  end

  @doc """
  Lists invoices with count for pagination.

  Invoices in the trash are left out, and not counted. `trashed: :only` lists
  just the trash (the one trashed last first), `trashed: :include` both.
  """
  def list_invoices_with_count(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)
    offset = (page - 1) * per_page
    search = Keyword.get(opts, :search)
    status = Keyword.get(opts, :status)
    trashed = trashed_option(opts)

    base_query = scope_trashed(Invoice, trashed)

    base_query =
      case status do
        nil -> base_query
        status -> where(base_query, [i], i.status == ^status)
      end

    base_query =
      case search do
        nil ->
          base_query

        "" ->
          base_query

        search ->
          search_term = "%#{search}%"

          # A guest invoice has no user: its payer is the billing email.
          base_query
          |> join(:left, [i], u in assoc(i, :user))
          |> where(
            [i, u],
            ilike(i.invoice_number, ^search_term) or
              ilike(u.email, ^search_term) or
              ilike(fragment("?->>'email'", i.billing_details), ^search_term)
          )
      end

    total = repo().aggregate(base_query, :count, :uuid)

    preloads = Keyword.get(opts, :preload, [:order])

    invoices =
      base_query
      |> order_listing(trashed)
      |> limit(^per_page)
      |> offset(^offset)
      |> preload(^preloads)
      |> repo().all()

    {invoices, total}
  end

  @doc """
  Gets an invoice by ID or UUID.
  """
  def get_invoice!(id) do
    case get_invoice(id) do
      nil -> raise Ecto.NoResultsError, queryable: Invoice
      invoice -> invoice
    end
  end

  @doc """
  Gets an invoice by ID or UUID with optional preloads.
  """
  def get_invoice(id, opts \\ [])

  def get_invoice(id, opts) when is_binary(id) do
    preloads = Keyword.get(opts, :preload, [:order])

    if UUIDUtils.valid?(id) do
      Invoice
      |> where([i], i.uuid == ^id)
      |> preload(^preloads)
      |> repo().one()
    else
      nil
    end
  end

  def get_invoice(_, _opts), do: nil

  @doc """
  Lists invoices for a specific order.

  Invoices in the trash are left out; `trashed: :only` lists just those,
  `trashed: :include` all of them.
  """
  def list_invoices_for_order(order_uuid, opts \\ []) when is_binary(order_uuid) do
    Invoice
    |> scope_trashed(trashed_option(opts))
    |> where([i], i.order_uuid == ^order_uuid)
    |> order_by([i], desc: i.inserted_at)
    |> repo().all()
  end

  @doc """
  Gets an invoice by invoice number.
  """
  def get_invoice_by_number(invoice_number) do
    Invoice
    |> where([i], i.invoice_number == ^invoice_number)
    |> preload([:order])
    |> repo().one()
  end

  @doc """
  Creates an invoice from an order.

  Returns `{:error, :order_trashed}` for an order in the trash (checked on the
  stored row, and returned as a value: your transaction stays usable).

  An order that has a user by now gives it to the invoice, also when the struct
  passed in is from before it got one (`assign_order_user/3`).

  #{@create_note}
  """
  def create_invoice_from_order(order, opts \\ [])

  def create_invoice_from_order(%Order{trashed_at: %DateTime{}}, _opts),
    do: {:error, :order_trashed}

  def create_invoice_from_order(%Order{} = order, opts) do
    config = get_config()

    opts =
      opts
      |> Keyword.put_new(:due_days, config.invoice_due_days)
      |> Keyword.put_new(:bank_details, get_bank_details())
      |> Keyword.put_new(:payment_terms, get_payment_terms())

    source =
      if blank_number?(opts[:invoice_number]),
        do: :generate,
        else: {:supplied, opts[:invoice_number]}

    build = fn number ->
      opts = if source == :generate, do: Keyword.put(opts, :invoice_number, number), else: opts
      order |> Invoice.from_order(opts) |> Invoice.changeset(%{})
    end

    insert_invoice(build, config, source, order.uuid, &guard_invoice_from_order/1)
  end

  # The PubSub event goes out after the transaction that inserts the invoice
  # has ended - the commit, unless the caller's own transaction encloses this
  # call.
  #
  # An invoice of an order that is in the trash is refused (`:order_trashed`),
  # checked in the insert's transaction with the order row locked (see `ensure_order_takes_invoice/1`).
  defp insert_invoice(build, config, source, order_uuid, check \\ &ensure_order_takes_invoice/1) do
    guard = fn -> check.(order_uuid) end
    draft = build.(nil)

    case draft |> Ecto.Changeset.get_field(:currency) |> check_ledger_currency() do
      :ok ->
        insert_numbered_invoice(build, config, source, guard)

      {:error, :currency_too_precise} ->
        {:error, too_precise_currency_error(%{draft | action: :insert})}
    end
  end

  @doc """
  `:ok`, or `{:error, :currency_too_precise}` for a currency with more than two
  decimal places in `phoenix_kit_currencies` (BHD, KWD, ...): the ledger's amounts
  are `numeric(15,2)`, so such an amount would be rounded on the way in. A code
  the currency table does not know is left to the rest of billing, as before.
  """
  def check_ledger_currency(code) when is_binary(code) do
    case MinorUnits.decimal_places(code) do
      {:ok, places} when places > 2 -> {:error, :currency_too_precise}
      _ -> :ok
    end
  end

  def check_ledger_currency(_code), do: :ok

  defp insert_numbered_invoice(build, config, source, guard) do
    case insert_numbered(build, "invoice", config.invoice_prefix, :invoice_number, source,
           other_numbers: [receipt_number: "receipt"],
           guard: guard
         ) do
      {:ok, created_invoice} ->
        Events.broadcast_invoice_created(created_invoice)
        {:ok, created_invoice}

      error ->
        error
    end
  end

  @doc """
  Creates a standalone invoice (without order).

  With an `order_uuid` it is held to the same rule as `create_invoice_from_order/2`:
  `{:error, :order_trashed}` when the order is in the trash.

  #{@create_note}
  """
  def create_invoice(user_or_uuid, attrs) do
    user_uuid = extract_user_uuid(user_or_uuid)
    config = get_config()

    # Keys of the style the caller used (a changeset refuses a map with both).
    string_keyed? = string_keyed?(attrs)
    key = fn name -> if string_keyed?, do: Atom.to_string(name), else: name end
    attrs = Map.put(attrs, key.(:user_uuid), user_uuid)

    {source, attrs} = number_source(attrs, :invoice_number, key.(:invoice_number))

    build = fn number ->
      attrs = if number, do: Map.put(attrs, key.(:invoice_number), number), else: attrs
      Invoice.changeset(%Invoice{}, attrs)
    end

    order_uuid = Map.get(attrs, :order_uuid) || Map.get(attrs, "order_uuid")
    insert_invoice(build, config, source, order_uuid)
  end

  @doc """
  Creates an invoice for a payer WITHOUT an account - a guest booking a class, a
  customer paying by link - identified by an email.

  `guest` holds the payer's details: `:email` (required, checked for shape) and
  any of `:name`, `:first_name`, `:last_name`, `:phone`, `:company_name`,
  `:address_line1`, `:city`, `:postal_code`, `:country` (string or atom keys).
  They become the invoice's `billing_details` (with `"type" => "individual"` unless
  given), which is what prints on the invoice, receives its emails and is shown to
  admins as the payer ("Guest payer - no account"). The invoice has no
  `user_uuid`; billing V5 allows that for a payer with a billing email.

  `attrs` is what `create_invoice/2` takes (line items, totals, currency,
  `metadata` - e.g. the booking it pays for, which a durable
  `PhoenixKitBilling.InvoiceEvents` handler then reads back).

  The invoice starts as a draft, like any other. To bill the guest:

      {:ok, invoice} = Billing.create_guest_invoice(%{email: "ann@example.com", name: "Ann"}, attrs)
      {:ok, invoice, _email} =
        Billing.send_invoice(invoice, invoice_url: Billing.invoice_pay_url(invoice))

  The link (`invoice_pay_url/1`) opens the public payment page, where the guest
  pays through the providers' hosted checkout.

  Returns `{:ok, invoice}`, `{:error, :invalid_email}` or what `create_invoice/2`
  returns.
  """
  def create_guest_invoice(guest, attrs) when is_map(guest) and is_map(attrs) do
    details = guest_details(guest)

    if valid_guest_email?(details["email"]) do
      key = if string_keyed?(attrs), do: "billing_details", else: :billing_details

      existing =
        Map.get(attrs, :billing_details) || Map.get(attrs, "billing_details") || %{}

      attrs =
        attrs
        |> Map.drop([:billing_details, "billing_details", :user_uuid, "user_uuid"])
        |> Map.put(key, Map.merge(stringify_keys(existing), details))

      create_invoice(nil, attrs)
    else
      {:error, :invalid_email}
    end
  end

  @guest_fields ~w(email name first_name last_name phone company_name company_vat_number
                   address_line1 address_line2 city postal_code country type)

  defp guest_details(guest) do
    guest = stringify_keys(guest)

    @guest_fields
    |> Enum.reduce(%{}, fn field, acc ->
      case guest[field] do
        value when is_binary(value) ->
          case String.trim(value) do
            "" -> acc
            trimmed -> Map.put(acc, field, trimmed)
          end

        _ ->
          acc
      end
    end)
    |> Map.put_new("type", "individual")
  end

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp stringify_keys(_), do: %{}

  defp valid_guest_email?(email) when is_binary(email),
    do: String.match?(email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/)

  defp valid_guest_email?(_), do: false

  @doc """
  The absolute URL of `invoice`'s public payment page, signed for it
  (`PhoenixKitBilling.InvoiceLinks`). Send it only to the payer: it is the one
  credential the page asks for.
  """
  defdelegate invoice_pay_url(invoice), to: PhoenixKitBilling.InvoiceLinks, as: :pay_url

  @doc """
  The invoice a payment-page token names, or nil (invalid, expired or revoked; a
  draft not yet sent; in the trash).
  """
  defdelegate get_invoice_by_pay_token(token),
    to: PhoenixKitBilling.InvoiceLinks,
    as: :invoice_from_token

  @doc """
  Revokes every payment link issued for `invoice` so far (a link sent to the wrong
  address): they open nothing any more, and the next `invoice_pay_url/1` is a new
  link. Other invoices' links keep working. `{:ok, invoice}` or
  `{:error, :invoice_not_found}`.
  """
  defdelegate revoke_invoice_pay_links(invoice), to: PhoenixKitBilling.InvoiceLinks, as: :revoke

  # The order an invoice is created for, moved onto or restored onto must not be
  # in the trash (and a restore also not cancelled, below). Checked in the transaction that writes the
  # invoice, with the order row locked `FOR KEY SHARE` - what the invoice's
  # foreign key takes on the order anyway. That conflicts with the `FOR UPDATE`
  # of `trash_order/2`, so an order is trashed before this looks (and the invoice
  # is refused) or after the invoice is in (and the trash is refused), never in
  # between. The lock is taken BEFORE the invoice counter; see "Lock order" in
  # the `PhoenixKitBilling.Migrations` moduledoc.
  #
  # A cancelled order is refused only for a restore (`refuse_cancelled?`): an
  # invoice for a cancelled order could be created before the trash existed, and
  # the trash does not change that.
  defp ensure_order_takes_invoice(order_uuid, refuse_cancelled? \\ false) do
    case lock_order_state(order_uuid) do
      %{trashed_at: %DateTime{}} -> {:error, :order_trashed}
      %{status: "cancelled"} when refuse_cancelled? -> {:error, :order_cancelled}
      _ -> :ok
    end
  end

  # `ensure_order_takes_invoice/2` for an invoice made from an order struct,
  # which may be from before the order was given to a user: an invoice with no
  # user takes the stored order's, read under the same lock, so it cannot slip
  # past `assign_order_user/3`.
  defp guard_invoice_from_order(order_uuid) do
    case lock_order_state(order_uuid) do
      %{trashed_at: %DateTime{}} -> {:error, :order_trashed}
      %{user_uuid: owner} when is_binary(owner) -> {:ok, &put_invoice_user(&1, owner)}
      _ -> :ok
    end
  end

  defp put_invoice_user(changeset, user_uuid) do
    if Ecto.Changeset.get_field(changeset, :user_uuid),
      do: changeset,
      else: Ecto.Changeset.put_change(changeset, :user_uuid, user_uuid)
  end

  # `nil` for no order, an invalid uuid or an order that is gone (the invoice's
  # foreign key then says what is wrong).
  defp lock_order_state(order_uuid) do
    if is_binary(order_uuid) and UUIDUtils.valid?(order_uuid) do
      from(o in Order,
        where: o.uuid == ^order_uuid,
        lock: "FOR KEY SHARE",
        select: map(o, [:status, :trashed_at, :user_uuid])
      )
      |> repo().one()
    end
  end

  defp string_keyed?(attrs), do: attrs |> Map.keys() |> Enum.any?(&is_binary/1)

  # Whether the caller supplied the number, and the attrs to build from: a number
  # under either key counts (the atom key first), a nil or blank one does not -
  # the number is generated and no key of it is left behind. A supplied number
  # is kept under `key`, the style the rest of the attrs use.
  defp number_source(attrs, field, key) do
    names = [field, Atom.to_string(field)]
    rest = Map.drop(attrs, names)

    case names |> Enum.map(&Map.get(attrs, &1)) |> Enum.find(&(not blank_number?(&1))) do
      nil -> {:generate, rest}
      supplied -> {{:supplied, supplied}, Map.put(rest, key, supplied)}
    end
  end

  defp blank_number?(nil), do: true
  defp blank_number?(number) when is_binary(number), do: String.trim(number) == ""
  defp blank_number?(_number), do: false

  @doc """
  Updates a draft invoice.

  Takes a row lock on the invoice and checks that it is still a draft on the
  stored row, not the struct's. The status is not editable here (see
  `Invoice.changeset/2`).

  A new `invoice_number` or `receipt_number` of this year's shape with the
  configured prefix (`PREFIX-YYYY-NNNN`) lifts the year's counter for it to at
  least its NNNN, so the counter never reaches it (invoice row first, then the
  counter).

  Returns `{:ok, invoice}`, `{:error, :invoice_not_editable}`,
  `{:error, :invoice_trashed}` for an invoice in the trash,
  `{:error, :order_trashed}` when the edit moves it onto an order in the trash,
  `{:error, :invoice_not_found}` or `{:error, changeset}` (also for a currency
  with more than two decimal places, as `create_invoice/2` refuses it). Refusals are
  returned, not rolled back, so a transaction of the caller's stays usable.
  """
  def update_invoice(%Invoice{} = invoice, attrs) do
    unwrap_transaction(fn ->
      case fetch_locked_invoice(invoice) do
        nil ->
          {:error, :invoice_not_found}

        %Invoice{trashed_at: %DateTime{}} ->
          {:error, :invoice_trashed}

        locked ->
          update_locked_invoice(locked, attrs)
      end
    end)
  end

  defp update_locked_invoice(locked, attrs) do
    if Invoice.editable?(locked) do
      changeset = Invoice.changeset(locked, attrs)

      # Before the counter is touched: a refusal has written nothing.
      with :ok <- ensure_relinked_order_takes_invoice(changeset),
           {:ok, changeset} <- ensure_ledger_currency(changeset) do
        update_numbered_locked(changeset, invoice_number: "invoice", receipt_number: "receipt")
      end
    else
      {:error, :invoice_not_editable}
    end
  end

  # A draft moved to a currency the ledger cannot hold is refused as a new invoice
  # in it is (`check_ledger_currency/1`).
  defp ensure_ledger_currency(changeset) do
    case Ecto.Changeset.get_change(changeset, :currency) do
      nil ->
        {:ok, changeset}

      code ->
        case check_ledger_currency(code) do
          :ok ->
            {:ok, changeset}

          {:error, :currency_too_precise} ->
            {:error, too_precise_currency_error(%{changeset | action: :update})}
        end
    end
  end

  defp too_precise_currency_error(changeset) do
    Ecto.Changeset.add_error(
      changeset,
      :currency,
      "has more than two decimal places, which billing's amounts cannot hold"
    )
  end

  # An edit that moves the invoice onto another order is held to the rule for a
  # new invoice: the order must be able to take it.
  defp ensure_relinked_order_takes_invoice(changeset) do
    case Ecto.Changeset.get_change(changeset, :order_uuid) do
      nil -> :ok
      order_uuid -> ensure_order_takes_invoice(order_uuid)
    end
  end

  # Runs `fun` in a transaction and returns what it returned. For functions
  # that report a refusal as a value: nothing has been written when they do,
  # and a rollback would doom a transaction the caller may be holding.
  defp unwrap_transaction(fun) do
    case repo().transaction(fun) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Moves a draft invoice to the trash.

  Only a `draft` that was never sent goes there; an issued invoice is voided
  (`void_invoice/3`), never trashed. The status does not change, nothing is
  emailed, and nothing is deleted - **the invoice's number stays used**, so it is
  never handed out again. `restore_invoice/2` brings the invoice back.

  ## Options

  - `:actor_uuid` - the user who does it, kept in `trashed_by_uuid`

  Takes a row lock on the invoice and decides on the stored row, not the
  struct's: the invoice may have been sent or voided since it was read.

  Returns `{:ok, invoice}` (without the preloads of the struct passed in),
  `{:error, :invoice_not_trashable}`, `{:error, :already_trashed}` or
  `{:error, :invoice_not_found}`. Refusals are returned, not rolled back, so a
  transaction of the caller's stays usable. On success an `:invoice_trashed`
  event is broadcast (after the transaction, unless it is the caller's); no
  durable `PhoenixKitBilling.InvoiceEvents` event is enqueued.
  """
  def trash_invoice(%Invoice{} = invoice, opts \\ []) do
    result =
      unwrap_transaction(fn ->
        LockWait.limit(repo())

        case fetch_locked_invoice(invoice) do
          nil -> {:error, :invoice_not_found}
          locked -> trash_locked_invoice(locked, opts[:actor_uuid])
        end
      end)

    case result do
      {:ok, trashed} ->
        Events.broadcast_invoice_trashed(trashed)
        {:ok, trashed}

      error ->
        error
    end
  end

  defp trash_locked_invoice(locked, actor_uuid) do
    cond do
      Invoice.trashed?(locked) -> {:error, :already_trashed}
      not Invoice.trashable?(locked) -> {:error, :invoice_not_trashable}
      true -> locked |> Invoice.trash_changeset(actor_uuid) |> repo().update()
    end
  end

  @doc """
  Takes an invoice out of the trash. Nothing else about it changes.

  Takes a row lock on the invoice, and then on its order, and decides on the
  stored rows. A restored invoice is open again, so its order must be able to
  carry it: an order in the trash has no open invoice, a cancelled one takes none
  (an invoice trashed from it stays in the trash until the order is reinstated
  with `reinstate_order/3`; its number stays used), and an order that has another
  invoice which is neither void nor in the trash - paid, sent or draft - would
  get a second open invoice, so that is refused too.

  Returns `{:ok, invoice}` (without the preloads of the struct passed in),
  `{:error, :not_trashed}`, `{:error, :order_trashed}` when its order is in the
  trash, `{:error, :order_cancelled}` when it is cancelled,
  `{:error, :order_has_open_invoices}` when the order has another invoice that is
  neither void nor in the trash, or `{:error, :invoice_not_found}`. Refusals are
  returned, not rolled back. On success an `:invoice_restored` event is broadcast. The options are
  accepted for symmetry with `trash_invoice/2` and not used.
  """
  def restore_invoice(%Invoice{} = invoice, _opts \\ []) do
    result =
      unwrap_transaction(fn ->
        case fetch_locked_invoice(invoice) do
          nil ->
            {:error, :invoice_not_found}

          locked ->
            with true <- Invoice.trashed?(locked) || {:error, :not_trashed},
                 :ok <- ensure_order_takes_invoice(locked.order_uuid, true),
                 :ok <- ensure_no_other_open_invoice(locked) do
              locked |> Invoice.restore_changeset() |> repo().update()
            end
        end
      end)

    case result do
      {:ok, restored} ->
        Events.broadcast_invoice_restored(restored)
        {:ok, restored}

      error ->
        error
    end
  end

  # Under the order row lock `ensure_order_takes_invoice/2` took. An invoice
  # created for the order at the same moment is not seen: creating a second
  # invoice for an order is allowed, this only keeps a restore from adding one.
  defp ensure_no_other_open_invoice(%Invoice{order_uuid: nil}), do: :ok

  defp ensure_no_other_open_invoice(%Invoice{uuid: uuid, order_uuid: order_uuid}) do
    if repo().exists?(
         from(i in Invoice,
           where:
             i.order_uuid == ^order_uuid and i.uuid != ^uuid and i.status != "void" and
               is_nil(i.trashed_at)
         )
       ),
       do: {:error, :order_has_open_invoices},
       else: :ok
  end

  @doc """
  Sends an invoice (marks as sent and sends email).

  Options:
  - `:send_email` - Whether to send email (default: true)
  - `:invoice_url` - URL to view invoice online (optional)

  Returns `{:ok, invoice, email_result}` on success — the status/history
  update always commits independently of the email, so it's never folded
  into `{:error, _}`. `email_result` is `:skipped` when `:send_email` is
  `false`, otherwise whatever `send_invoice_email/2` returned — check it
  if the caller cares whether the customer was actually emailed, not
  just whether the invoice record itself updated.

  An invoice in the trash is refused with `{:error, :invoice_trashed}`, and
  nobody is emailed.
  """
  def send_invoice(invoice, opts \\ [])

  def send_invoice(%Invoice{trashed_at: %DateTime{}}, _opts), do: {:error, :invoice_trashed}

  def send_invoice(%Invoice{} = invoice, opts) do
    if Invoice.sendable?(invoice) or Invoice.resendable?(invoice) do
      do_send_invoice(invoice, opts)
    else
      {:error, :invoice_not_sendable}
    end
  end

  defp do_send_invoice(invoice, opts) do
    send_email? = Keyword.get(opts, :send_email, true)
    to_email = Keyword.get(opts, :to_email)

    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Determine recipient email
    recipient_email = to_email || invoice_recipient(invoice)

    if is_nil(recipient_email) do
      {:error, :no_recipient_email}
    else
      case record_invoice_sent(invoice, recipient_email) do
        {:ok, updated_invoice} ->
          updated_invoice = ensure_preloaded(updated_invoice, [:order, :user])

          # Broadcast invoice sent event
          Events.broadcast_invoice_sent(updated_invoice)

          # Send email if requested. The status/metadata update above
          # already committed - that part of "send invoice" genuinely
          # succeeded regardless of what happens next - so this can't
          # become part of an {:error, _} return without misreporting a
          # real, committed change as a failure. The email outcome is
          # carried as a third element instead: {:ok, invoice, :skipped}
          # when send_email? is false, otherwise whatever
          # send_invoice_email/2 returned, most importantly
          # {:error, :emails_module_not_installed} when that's what
          # happened - see B003. Callers that only need to know "did the
          # billing operation succeed" keep matching on {:ok, invoice, _};
          # callers that also care whether the customer was actually
          # emailed check the third element.
          email_result =
            if send_email? do
              send_invoice_email(updated_invoice, Keyword.put(opts, :to_email, recipient_email))
            else
              :skipped
            end

          {:ok, updated_invoice, email_result}

        error ->
          error
      end
    end
  end

  # The status change and the history entry, written on the LOCKED row. The
  # caller's struct may be minutes old: a void committed since must not be
  # undone by a send built from it ("sent" over "void", the void trail gone),
  # and the history is appended to what is stored, not to what was read. The
  # email goes out only after this has committed, so a refused send mails
  # nobody.
  defp record_invoice_sent(invoice, recipient_email) do
    unwrap_transaction(fn ->
      LockWait.limit(repo())

      case fetch_locked_invoice(invoice) do
        nil ->
          {:error, :invoice_not_found}

        locked ->
          with {:ok, changeset} <- send_changeset(locked) do
            send_entry = %{
              "sent_at" => UtilsDate.utc_now() |> DateTime.to_iso8601(),
              "email" => recipient_email
            }

            metadata = locked.metadata || %{}
            history = Map.get(metadata, "send_history", []) ++ [send_entry]

            changeset
            |> Ecto.Changeset.put_change(:metadata, Map.put(metadata, "send_history", history))
            |> repo().update()
          end
      end
    end)
  end

  defp send_changeset(locked) do
    cond do
      Invoice.trashed?(locked) -> {:error, :invoice_trashed}
      # First send - change status to "sent"
      Invoice.sendable?(locked) -> {:ok, Invoice.status_changeset(locked, "sent")}
      # Resend - don't change status, just record in history
      Invoice.resendable?(locked) -> {:ok, Ecto.Changeset.change(locked)}
      true -> {:error, :invoice_not_sendable}
    end
  end

  @doc """
  Sends invoice email to the customer.
  """
  def send_invoice_email(invoice, opts \\ [])

  def send_invoice_email(%Invoice{trashed_at: %DateTime{}}, _opts), do: {:error, :invoice_trashed}

  def send_invoice_email(%Invoice{} = invoice, opts) do
    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Use to_email from opts, or fall back to user email
    to_email = Keyword.get(opts, :to_email)
    recipient_email = to_email || invoice_recipient(invoice)

    case recipient_email do
      nil ->
        {:error, :no_recipient_email}

      email ->
        user = invoice.user
        variables = build_invoice_email_variables(invoice, user, opts)

        send_email_if_available(
          "billing_invoice",
          email,
          variables,
          email_send_opts("billing_invoice", variables, user, %{
            invoice_uuid: invoice.uuid,
            invoice_number: invoice.invoice_number
          })
        )
    end
  end

  @doc """
  Sends receipt for a paid invoice.

  Options:
  - `:send_email` - Whether to send email (default: true)
  - `:to_email` - Override recipient email address
  - `:receipt_url` - URL to view receipt online (optional)

  Returns `{:ok, invoice, email_result}` — see `send_invoice/2`'s own
  docs for what `email_result` means.
  """
  def send_receipt(%Invoice{} = invoice, opts \\ []) do
    cond do
      # Has receipt number - can send
      not is_nil(invoice.receipt_number) ->
        do_send_receipt(invoice, opts)

      # No receipt generated yet
      is_nil(invoice.receipt_number) ->
        {:error, :receipt_not_generated}

      true ->
        {:error, :receipt_not_sendable}
    end
  end

  defp do_send_receipt(invoice, opts) do
    send_email? = Keyword.get(opts, :send_email, true)
    to_email = Keyword.get(opts, :to_email)

    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Get recipient email
    recipient_email = to_email || invoice_recipient(invoice)

    if is_nil(recipient_email) do
      {:error, :no_recipient_email}
    else
      # Record in receipt_data.send_history (analogous to metadata.send_history for invoices)
      send_entry = %{
        "sent_at" => UtilsDate.utc_now() |> DateTime.to_iso8601(),
        "email" => recipient_email
      }

      current_receipt_data = invoice.receipt_data || %{}
      send_history = Map.get(current_receipt_data, "send_history", [])
      updated_send_history = send_history ++ [send_entry]
      updated_receipt_data = Map.put(current_receipt_data, "send_history", updated_send_history)

      changeset =
        invoice
        |> Ecto.Changeset.change(%{receipt_data: updated_receipt_data})

      case repo().update(changeset) do
        {:ok, updated_invoice} ->
          # Send email if requested. See do_send_invoice/3 for why the
          # email outcome is a third tuple element rather than folded
          # into {:ok, _} / {:error, _} - the receipt-data update above
          # already committed independently of whether the email goes
          # out.
          email_result =
            if send_email? do
              send_receipt_email(updated_invoice, Keyword.put(opts, :to_email, recipient_email))
            else
              :skipped
            end

          {:ok, updated_invoice, email_result}

        error ->
          error
      end
    end
  end

  @doc """
  Sends receipt email to the customer.
  """
  def send_receipt_email(%Invoice{} = invoice, opts \\ []) do
    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Use to_email from opts, or fall back to user email
    to_email = Keyword.get(opts, :to_email)
    recipient_email = to_email || invoice_recipient(invoice)

    case recipient_email do
      nil ->
        {:error, :no_recipient_email}

      email ->
        user = invoice.user
        variables = build_receipt_email_variables(invoice, user, opts)

        send_email_if_available(
          "billing_receipt",
          email,
          variables,
          email_send_opts("billing_receipt", variables, user, %{
            invoice_uuid: invoice.uuid,
            receipt_number: invoice.receipt_number,
            invoice_number: invoice.invoice_number
          })
        )
    end
  end

  @doc """
  Sends a credit note email for a refund transaction.

  ## Parameters

  - `invoice` - The invoice associated with the refund
  - `transaction` - The refund transaction
  - `opts` - Options:
    - `:to_email` - Override recipient email
    - `:credit_note_url` - URL to view credit note online

  Returns `{:ok, transaction, email_result}` — see `send_invoice/2`'s own
  docs for what `email_result` means.

  ## Examples

      {:ok, transaction, _email_result} =
        Billing.send_credit_note(invoice, transaction, credit_note_url: "https://...")
  """
  def send_credit_note(%Invoice{} = invoice, %Transaction{} = transaction, opts \\ []) do
    # Verify transaction is a refund
    if Transaction.refund?(transaction) do
      do_send_credit_note(invoice, transaction, opts)
    else
      {:error, :not_a_refund}
    end
  end

  defp do_send_credit_note(invoice, transaction, opts) do
    send_email? = Keyword.get(opts, :send_email, true)
    to_email = Keyword.get(opts, :to_email)

    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Get recipient email
    recipient_email = to_email || invoice_recipient(invoice)

    if is_nil(recipient_email) do
      {:error, :no_recipient_email}
    else
      # Record in transaction metadata.send_history
      send_entry = %{
        "sent_at" => UtilsDate.utc_now() |> DateTime.to_iso8601(),
        "email" => recipient_email
      }

      current_metadata = transaction.metadata || %{}
      send_history = Map.get(current_metadata, "credit_note_send_history", [])
      updated_send_history = send_history ++ [send_entry]

      updated_metadata =
        Map.put(current_metadata, "credit_note_send_history", updated_send_history)

      changeset =
        transaction
        |> Ecto.Changeset.change(%{metadata: updated_metadata})

      case repo().update(changeset) do
        {:ok, updated_transaction} ->
          # Broadcast credit note sent event
          Events.broadcast_credit_note_sent(invoice, updated_transaction)

          # Send email if requested. See do_send_invoice/3 for why the
          # email outcome is a third tuple element.
          email_result =
            if send_email? do
              send_credit_note_email(
                invoice,
                updated_transaction,
                Keyword.put(opts, :to_email, recipient_email)
              )
            else
              :skipped
            end

          {:ok, updated_transaction, email_result}

        error ->
          error
      end
    end
  end

  @doc """
  Sends credit note email to the customer.
  """
  def send_credit_note_email(%Invoice{} = invoice, %Transaction{} = transaction, opts \\ []) do
    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Use to_email from opts, or fall back to user email
    to_email = Keyword.get(opts, :to_email)
    recipient_email = to_email || invoice_recipient(invoice)

    case recipient_email do
      nil ->
        {:error, :no_recipient_email}

      email ->
        user = invoice.user
        variables = build_credit_note_email_variables(invoice, transaction, user, opts)

        send_email_if_available(
          "billing_credit_note",
          email,
          variables,
          email_send_opts("billing_credit_note", variables, user, %{
            invoice_uuid: invoice.uuid,
            transaction_uuid: transaction.uuid,
            invoice_number: invoice.invoice_number,
            transaction_number: transaction.transaction_number
          })
        )
    end
  end

  @doc false
  def build_credit_note_email_variables(invoice, transaction, user, opts) do
    credit_note_url = Keyword.get(opts, :credit_note_url, "")
    billing_details = invoice.billing_details || %{}
    prefix = Settings.get_setting("billing_credit_note_prefix", "CN")
    suffix = transaction.transaction_number |> String.replace(~r/^TXN-/, "")
    credit_note_number = "#{prefix}-#{suffix}"
    company = get_company_details(user)

    %{
      "user_email" => (user && user.email) || Invoice.payer_email(invoice.billing_details),
      "user_name" => extract_user_name(billing_details, user),
      "credit_note_number" => credit_note_number,
      "invoice_number" => invoice.invoice_number,
      "refund_date" => format_date(transaction.inserted_at, user),
      "refund_amount" => format_decimal(Decimal.abs(transaction.amount)),
      "refund_reason" => transaction.description || "Refund issued",
      "transaction_number" => transaction.transaction_number,
      "currency" => transaction.currency,
      "company_name" => company.name,
      "company_address" => company.address,
      "company_vat" => company.vat,
      "credit_note_url" => credit_note_url
    }
    |> Map.merge(DocumentBranding.email_variables())
  end

  @doc """
  Sends a payment confirmation email for an individual payment transaction.

  ## Parameters

  - `invoice` - The invoice associated with the payment
  - `transaction` - The payment transaction
  - `opts` - Options including:
    - `:to_email` - Override recipient email address
    - `:payment_url` - URL to view payment confirmation online
    - `:send_email` - Whether to send email (default: true)

  Returns `{:ok, transaction, email_result}` — see `send_invoice/2`'s own
  docs for what `email_result` means.
  """
  def send_payment_confirmation(%Invoice{} = invoice, %Transaction{} = transaction, opts \\ []) do
    # Verify transaction is a payment (positive amount)
    if Transaction.payment?(transaction) do
      do_send_payment_confirmation(invoice, transaction, opts)
    else
      {:error, :not_a_payment}
    end
  end

  defp do_send_payment_confirmation(invoice, transaction, opts) do
    send_email? = Keyword.get(opts, :send_email, true)
    to_email = Keyword.get(opts, :to_email)

    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Get recipient email
    recipient_email = to_email || invoice_recipient(invoice)

    if is_nil(recipient_email) do
      {:error, :no_recipient_email}
    else
      # Record in transaction metadata.payment_confirmation_send_history
      send_entry = %{
        "sent_at" => UtilsDate.utc_now() |> DateTime.to_iso8601(),
        "email" => recipient_email
      }

      current_metadata = transaction.metadata || %{}
      send_history = Map.get(current_metadata, "payment_confirmation_send_history", [])
      updated_send_history = send_history ++ [send_entry]

      updated_metadata =
        Map.put(current_metadata, "payment_confirmation_send_history", updated_send_history)

      changeset =
        transaction
        |> Ecto.Changeset.change(%{metadata: updated_metadata})

      case repo().update(changeset) do
        {:ok, updated_transaction} ->
          # Send email if requested. See do_send_invoice/3 for why the
          # email outcome is a third tuple element.
          email_result =
            if send_email? do
              send_payment_confirmation_email(
                invoice,
                updated_transaction,
                Keyword.put(opts, :to_email, recipient_email)
              )
            else
              :skipped
            end

          {:ok, updated_transaction, email_result}

        error ->
          error
      end
    end
  end

  @doc """
  Sends payment confirmation email to the customer.
  """
  def send_payment_confirmation_email(
        %Invoice{} = invoice,
        %Transaction{} = transaction,
        opts \\ []
      ) do
    # Preload user if not loaded
    invoice = ensure_preloaded(invoice, [:order, :user])

    # Use to_email from opts, or fall back to user email
    to_email = Keyword.get(opts, :to_email)
    recipient_email = to_email || invoice_recipient(invoice)

    case recipient_email do
      nil ->
        {:error, :no_recipient_email}

      email ->
        user = invoice.user
        variables = build_payment_confirmation_email_variables(invoice, transaction, user, opts)

        send_email_if_available(
          "billing_payment_confirmation",
          email,
          variables,
          email_send_opts("billing_payment_confirmation", variables, user, %{
            invoice_uuid: invoice.uuid,
            transaction_uuid: transaction.uuid,
            invoice_number: invoice.invoice_number,
            transaction_number: transaction.transaction_number
          })
        )
    end
  end

  @doc false
  def build_payment_confirmation_email_variables(invoice, transaction, user, opts) do
    payment_url = Keyword.get(opts, :payment_url, "")
    billing_details = invoice.billing_details || %{}
    prefix = Settings.get_setting("billing_payment_confirmation_prefix", "PMT")
    suffix = transaction.transaction_number |> String.replace(~r/^TXN-/, "")
    confirmation_number = "#{prefix}-#{suffix}"
    company = get_company_details(user)

    # Calculate remaining balance
    remaining_balance = Decimal.sub(invoice.total, invoice.paid_amount || Decimal.new(0))
    is_final_payment = Decimal.lte?(remaining_balance, Decimal.new(0))

    %{
      "user_email" => (user && user.email) || Invoice.payer_email(invoice.billing_details),
      "user_name" => extract_user_name(billing_details, user),
      "confirmation_number" => confirmation_number,
      "invoice_number" => invoice.invoice_number,
      "payment_date" => format_date(transaction.inserted_at, user),
      "payment_amount" => format_decimal(transaction.amount),
      "payment_method" => String.capitalize(transaction.payment_method || "bank"),
      "transaction_number" => transaction.transaction_number,
      "invoice_total" => format_decimal(invoice.total),
      "total_paid" => format_decimal(invoice.paid_amount),
      "remaining_balance" => format_decimal(Decimal.max(remaining_balance, Decimal.new(0))),
      "is_final_payment" => is_final_payment,
      "currency" => invoice.currency,
      "company_name" => company.name,
      "company_address" => company.address,
      "company_vat" => company.vat,
      "payment_url" => payment_url
    }
    |> Map.merge(DocumentBranding.email_variables())
  end

  @doc false
  # The options of one financial email's send, in one place so a test can see
  # exactly what reaches `PhoenixKit.Mailer.send_from_template/4`:
  #
  #   * `:defaults` — this package's own copy (`EmailDefaults`), so the four
  #     emails keep sending once the `phoenix_kit_email_templates` table is
  #     retired. The button to the document online is left out when the send
  #     has no link for it. The database row still wins over it, so nothing
  #     changes for an install that has one.
  #   * `:layout` — core's layout in the `billing` group, so a host can give
  #     billing emails their own `_layout-billing`, `_header-billing` or
  #     `_footer-billing`.
  #   * `:locale` — the customer's own preference. The recipient handed to the
  #     mailer is a bare address, which carries none, so without this every
  #     billing email went out in the site's default language.
  @spec email_send_opts(String.t(), map(), map() | nil, map()) :: keyword()
  def email_send_opts(template, variables, user, metadata) do
    locale = RecipientLocale.for_rendering(user)
    base_locale = base_locale(locale)
    defaults = EmailDefaults.defaults_for(template, variables)

    localized_defaults =
      if defaults do
        fn -> Gettext.with_locale(PhoenixKitBilling.Gettext, base_locale, defaults) end
      end

    [
      user_uuid: user && user.uuid,
      locale: locale,
      metadata: metadata,
      defaults: localized_defaults,
      layout: EmailDefaults.layout_group()
    ]
  end

  defp recipient_base_locale(user), do: user |> RecipientLocale.for_rendering() |> base_locale()

  @doc false
  # A locale's base language code: "uk" for "uk-UA", "en" for "en_GB". The
  # catalogues and country names are keyed by it.
  @spec base_locale(String.t()) :: String.t()
  def base_locale(locale), do: locale |> String.split(["-", "_"]) |> hd() |> String.downcase()

  # Sends email via PhoenixKit.Modules.Emails.Templates if available, carrying
  # this package's own default content so the send survives that package's
  # templates table being retired. Dropping the emails dependency outright is
  # deliberately NOT done here: `{:error, :emails_module_not_installed}` is a
  # contract the invoice detail UI and four regression tests hold, and Phase B
  # of the table retirement does not need it broken.
  # Uses apply/3 to avoid compile-time warnings when phoenix_kit_emails is not installed.
  #
  # Checks `Templates` itself, not the `PhoenixKit.Modules.Emails` namespace
  # module one level up — the two can be loaded independently (a host with
  # phoenix_kit_emails installed but pinned to a release that renamed or
  # dropped `Templates.send_email/4` would have the former without the
  # latter), and `apply/3` on a function that doesn't exist raises
  # `UndefinedFunctionError` instead of falling through to the "not
  # available" branch below.
  #
  # Not installed is a legitimate configuration — most hosts don't install
  # phoenix_kit_emails — but returning bare `:ok` for it made "the email
  # was sent" and "there is no email system to send it with" identical to
  # every caller, and invisible to an operator who never compares against
  # what they expected. Logged and returned as a distinguishable error
  # instead, matching the `{:error, :no_recipient_email}` shape these
  # callers already return for the other way sending can fail. No PII in
  # the log line — `notifications.ex`'s "money copy carries no PII"
  # principle applies here too: metadata (invoice/transaction uuids) is
  # fine, the raw recipient address is not.
  #
  # The *return value* is `{:error, :emails_module_not_installed}` on
  # every single call, unconditionally — every caller must always be
  # able to tell this apart from success. This is the ONLY thing this
  # function itself is responsible for guaranteeing: what a caller two
  # or three frames up eventually does with that return value is a
  # separate concern (see `do_send_invoice/3` — B003 round 2 found that
  # its `if send_email? do send_invoice_email(...) end` used to discard
  # this exact return value entirely, so `send_invoice/2` always reported
  # `{:ok, invoice}` regardless of whether the email went anywhere; fixed
  # there by carrying the result through as a third tuple element instead
  # of relying on the log below to be the only record).
  #
  # The *log line* is a separate, strictly secondary concern with a
  # different right answer: on an install that has deliberately not
  # installed phoenix_kit_emails (the owner's own case this contract
  # started from), every invoice/receipt/credit-note/payment-confirmation
  # email attempt would otherwise log an identical `:warning` — real
  # noise for a known, accepted configuration, not new information after
  # the first one. `:warning` (not a quieter level) stays the severity,
  # since this project's own `config/test.exs` pins `:logger, level:
  # :warning` — a common production floor too — and a quieter level
  # risks the message never appearing anywhere at all. So: log once per
  # BEAM boot at `:warning`, via `:persistent_term` (write-once,
  # read-cheap, exactly this shape). This is now safe to deduplicate
  # PRECISELY BECAUSE the return value above is never deduplicated —
  # every individual failure is still fully addressable through the
  # caller's own return value; the log is a "here's the pattern, and
  # here's one example of it" breadcrumb for someone grepping server
  # logs without correlating application state, not the only record of
  # any given instance. Its metadata is labeled as belonging to that one
  # first occurrence, not implied to describe every occurrence.
  defp send_email_if_available(template, email, variables, opts) do
    if Code.ensure_loaded?(PhoenixKit.Modules.Emails.Templates) and
         function_exported?(PhoenixKit.Modules.Emails.Templates, :send_email, 4) do
      # `opts` come from `email_send_opts/4`: this package's own defaults,
      # the `billing` layout group and the customer's locale.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(PhoenixKit.Modules.Emails.Templates, :send_email, [template, email, variables, opts])
    else
      warn_emails_unavailable_once(template, opts)
      {:error, :emails_module_not_installed}
    end
  end

  @emails_unavailable_warned_key {__MODULE__, :emails_unavailable_warned}

  defp warn_emails_unavailable_once(template, opts) do
    if :persistent_term.get(@emails_unavailable_warned_key, false) do
      :ok
    else
      :persistent_term.put(@emails_unavailable_warned_key, true)

      Logger.warning(
        "[Billing] phoenix_kit_emails is not installed - #{template} email not sent " <>
          "(first occurrence this run: #{inspect(Keyword.get(opts, :metadata, %{}))}). " <>
          "This condition won't change until the app restarts, so this line won't repeat " <>
          "for later occurrences - each send_*_email/2,3 call still returns " <>
          "{:error, :emails_module_not_installed} on every attempt, so check the caller's " <>
          "own return value/handling for any specific instance, not this log."
      )
    end
  end

  @doc false
  # Test-only: `:persistent_term` state outlives individual tests, so a
  # test asserting on the warn-once log needs to clear this between runs
  # rather than race whichever test happens to trigger it first.
  def reset_emails_unavailable_warning! do
    :persistent_term.erase(@emails_unavailable_warned_key)
    :ok
  end

  @doc false
  def build_receipt_email_variables(invoice, user, opts) do
    receipt_url = Keyword.get(opts, :receipt_url, "")
    billing_details = invoice.billing_details || %{}
    company = get_company_details(user)

    %{
      "user_email" => (user && user.email) || Invoice.payer_email(invoice.billing_details),
      "user_name" => extract_user_name(billing_details, user),
      "receipt_number" => invoice.receipt_number,
      "invoice_number" => invoice.invoice_number,
      "payment_date" => format_date(invoice.paid_at, user),
      "subtotal" => format_decimal(invoice.subtotal),
      "tax_amount" => format_decimal(invoice.tax_amount),
      "total" => format_decimal(invoice.total),
      "paid_amount" => format_decimal(invoice.paid_amount),
      "currency" => invoice.currency,
      "line_items_html" => EmailDefaults.line_items_html(invoice.line_items),
      "line_items_table_html" =>
        EmailDefaults.line_items_table_html(invoice.line_items, invoice.currency),
      "line_items_text" => EmailDefaults.line_items_text(invoice.line_items),
      "company_name" => company.name,
      "company_address" => company.address,
      "company_vat" => company.vat,
      "receipt_url" => receipt_url
    }
    |> Map.merge(DocumentBranding.email_variables())
  end

  defp ensure_preloaded(%{__struct__: _} = struct, preloads) do
    Enum.reduce(preloads, struct, fn preload, acc ->
      case Map.get(acc, preload) do
        %Ecto.Association.NotLoaded{} -> repo().preload(acc, preload)
        _ -> acc
      end
    end)
  end

  @doc false
  # Public for the email tests only: what each placeholder of the defaults is
  # filled with.
  def build_invoice_email_variables(invoice, user, opts) do
    invoice_url = Keyword.get(opts, :invoice_url, "")
    invoice_bank = invoice.bank_details || %{}
    billing_details = invoice.billing_details || %{}
    company = get_company_details(user)
    bank = Organization.get_bank_details()

    %{
      "user_email" => (user && user.email) || Invoice.payer_email(invoice.billing_details),
      "user_name" => extract_user_name(billing_details, user),
      "invoice_number" => invoice.invoice_number,
      "invoice_date" => format_date(invoice.inserted_at, user),
      "due_date" => format_date(invoice.due_date, user),
      "subtotal" => format_decimal(invoice.subtotal),
      "tax_amount" => format_decimal(invoice.tax_amount),
      "total" => format_decimal(invoice.total),
      "currency" => invoice.currency,
      "line_items_html" => EmailDefaults.line_items_html(invoice.line_items),
      "line_items_table_html" =>
        EmailDefaults.line_items_table_html(invoice.line_items, invoice.currency),
      "line_items_text" => EmailDefaults.line_items_text(invoice.line_items),
      "company_name" => company.name,
      "company_address" => company.address,
      "company_vat" => company.vat,
      "bank_name" => invoice_bank["bank_name"] || bank["bank_name"] || "",
      "bank_iban" => invoice_bank["iban"] || bank["iban"] || "",
      "bank_swift" => invoice_bank["swift"] || bank["swift"] || "",
      "payment_terms" =>
        invoice.payment_terms ||
          Settings.get_setting("billing_payment_terms", "Payment due within 14 days."),
      "invoice_url" => invoice_url
    }
    |> Map.merge(DocumentBranding.email_variables())
  end

  defp extract_user_name(%{"company_name" => name}, _user) when is_binary(name) and name != "",
    do: name

  defp extract_user_name(%{"first_name" => first, "last_name" => last}, _user)
       when is_binary(first) and first != "",
       do: "#{first} #{last}"

  defp extract_user_name(_billing, %{first_name: first, last_name: last})
       when is_binary(first) and first != "",
       do: "#{first} #{last}"

  defp extract_user_name(%{"name" => name}, _user) when is_binary(name) and name != "",
    do: name

  # A guest payer (billing V5) has no user — their details are the invoice's.
  defp extract_user_name(billing, nil), do: Invoice.payer_email(billing)

  defp extract_user_name(_billing, user), do: user.email

  # Who an invoice's mail goes to: the user's address, or — for a guest
  # payer (billing V5) — the email on the invoice's billing details.
  defp invoice_recipient(%Invoice{user: %{email: email}}) when is_binary(email), do: email
  defp invoice_recipient(%Invoice{billing_details: details}), do: Invoice.payer_email(details)

  defp format_date(date, user) do
    RecipientLocale.in_locale(RecipientLocale.for_rendering(user), fn ->
      EmailDefaults.format_date(date)
    end)
  end

  defp format_decimal(nil), do: "0.00"
  defp format_decimal(%Decimal{} = d), do: Decimal.to_string(d, :normal)

  @doc """
  Marks an invoice as paid (generates receipt).

  Takes the invoice row lock, then a transaction number (for the settlement
  row) and a receipt number. A linked order is moved in the same transaction, so
  the invoice and the order are paid together or not at all. #{@payment_note}
  """
  def mark_invoice_paid(invoice, admin_user \\ nil)

  def mark_invoice_paid(%Invoice{trashed_at: %DateTime{}}, _admin_user),
    do: {:error, :invoice_trashed}

  def mark_invoice_paid(%Invoice{} = invoice, admin_user) do
    if Invoice.payable?(invoice) do
      config = get_config()

      result =
        repo().transaction(fn ->
          LockWait.limit(repo())

          # Same FOR UPDATE row lock record_payment/3 takes. Without it a
          # concurrent payment and a mark-paid each compute the outstanding
          # balance from their own pre-transaction read and both record it,
          # putting more in the ledger than the invoice bills - the very
          # overpayment the balance check exists to prevent.
          locked = lock_invoice_for_update(invoice)

          # The payable? check above ran on the caller's struct, before the
          # lock. A void committed in between would otherwise get its status
          # overwritten by "paid" (and the transition validation raises).
          if Invoice.trashed?(locked), do: repo().rollback(:invoice_trashed)
          unless Invoice.payable?(locked), do: repo().rollback(:invoice_not_payable)

          # A settlement needs a LEDGER ROW, not just a status and a number.
          # Without one the invoice reads paid while its transactions sum to
          # zero, and a later refund recalculates paid_amount from those
          # transactions - producing a NEGATIVE amount that rolls the refund
          # back. The operator is left unable to refund an invoice the
          # system says was paid.
          #
          # A failed insert ROLLS BACK rather than being discarded: committing
          # the status without the row is exactly the inconsistency this
          # transaction exists to close, and swallowing the error would let it
          # come back silently.
          case record_settlement_transaction(locked, admin_user) do
            {:error, reason} ->
              repo().rollback(reason)

            # A run of taken transaction numbers: nothing has been written, and
            # the counter keeps its progress past them.
            {:exhausted, changeset} ->
              {:exhausted, changeset}

            _recorded_or_nothing_to_record ->
              # Taken here, with the invoice locked, so a failure above gives
              # no receipt number away.
              receipt_number = next_number("receipt", config.receipt_prefix, current_year())

              paid =
                locked
                |> Invoice.paid_changeset(receipt_number)
                |> repo().update!()

              # Committed with the payment or not at all — see InvoiceEvents.
              InvoiceEvents.enqueue(:paid, paid)

              # Here, as in record_payment/3: after the commit, a crash left a paid
              # invoice on an unpaid order, and no order event to say so.
              {paid, maybe_mark_linked_order_paid(paid)}
          end
        end)

      case result do
        {:ok, {:exhausted, changeset}} ->
          {:error, changeset}

        {:ok, {paid_invoice, order_broadcasts}} ->
          Events.broadcast_invoice_paid(paid_invoice)
          Enum.each(order_broadcasts, fn {fun, arg} -> apply(Events, fun, [arg]) end)
          _ = resume_paid_subscription(paid_invoice)
          _ = CheckoutClosing.after_payment(paid_invoice.uuid)
          {:ok, paid_invoice}

        error ->
          error
      end
    else
      {:error, :invoice_not_payable}
    end
  end

  # A subscription's period invoice paid outside a charge (bank transfer marked paid,
  # or a payment recorded by hand) leaves the subscription past due until something
  # runs its charge again, which finds the invoice paid and starts the next period.
  # Dunning does that, but only on its next day — and without a card it used to skip
  # the charge altogether. Queue it now, after the commit. Inside a transaction this is
  # the charge itself recording its payment (`SubscriptionCharge`), which moves the
  # period on in the same transaction: nothing to queue.
  #
  # Only when the paid invoice leaves the CURRENT period paid. Any other invoice of a
  # past-due subscription paid in full would queue a dunning run that finds the period
  # unpaid and charges the card off its daily schedule.
  # Carry that period into the job too: by the time it runs, another retry may have
  # moved the subscription on and a later renewal may have failed.
  #
  # Unique among jobs ready to run only: the worker's own uniqueness covers every state
  # for an hour, so it would drop this job next to the retry scheduled for tomorrow.
  #
  # Never raises: the payment is committed, and a crash here would report it to the
  # caller as failed (an operator clicking again, a provider redelivering the webhook).
  # The retry already scheduled moves the subscription on without this one.
  defp resume_paid_subscription(%Invoice{subscription_uuid: uuid}) when is_binary(uuid) do
    with false <- repo().in_transaction?(),
         period_end when is_binary(period_end) <- past_due_paid_period(uuid) do
      %{subscription_uuid: uuid, period_end: period_end}
      |> SubscriptionDunningWorker.new(
        unique: [period: 3600, keys: [:subscription_uuid, :period_end], states: [:available]]
      )
      |> Oban.insert()
      |> case do
        {:ok, _job} -> :ok
        {:error, reason} -> warn_not_resumed(uuid, reason)
      end
    else
      _ -> :ok
    end
  rescue
    error -> warn_not_resumed(uuid, error, __STACKTRACE__)
  end

  defp resume_paid_subscription(_invoice), do: :ok

  defp warn_not_resumed(subscription_uuid, reason, stacktrace \\ []) do
    metadata = if stacktrace == [], do: [], else: [crash_reason: {reason, stacktrace}]

    Logger.warning(
      "Subscription #{subscription_uuid} stays past due until its next retry: " <>
        "could not queue one now: #{inspect(reason)}",
      metadata
    )

    :ok
  end

  defp past_due_paid_period(subscription_uuid) do
    case repo().get_by(PhoenixKitBilling.Subscription,
           uuid: subscription_uuid,
           status: "past_due"
         ) do
      nil ->
        nil

      subscription ->
        if SubscriptionCharge.period_paid?(subscription),
          do: DateTime.to_iso8601(subscription.current_period_end)
    end
  end

  # The outstanding balance, recorded as an offline payment so the ledger
  # matches the invoice. Nothing to record when it is already settled.
  defp record_settlement_transaction(%Invoice{} = invoice, admin_user) do
    outstanding = Invoice.remaining_amount(invoice)

    if Decimal.positive?(outstanding) do
      attrs = %{
        amount: outstanding,
        payment_method: "bank",
        description: "Marked as paid"
      }

      invoice
      |> build_transaction_attrs(outstanding, attrs, admin_user)
      |> insert_transaction()
    else
      :ok
    end
  end

  @doc """
  Voids an invoice.

  The trail goes into the invoice's `metadata["void"]` as `"reason"` (trimmed,
  `nil` when blank), `"by_uuid"` and `"at"`. `notes` is never touched: it is
  customer-visible and printed on the invoice.

  ## Options

  - `:actor_uuid` - the user who voids the invoice
  - `:close_checkout` - `false` skips closing an open checkout session (below);
    default `true`
  - `:void_under_review` - `true` voids an invoice that has a payment under review
    (below); default `false`

  Takes a row lock on the invoice for the duration of the call and checks
  `Invoice.voidable?/1` against the stored row, not the struct's, so a payment
  committed since the struct was read is not overwritten. Call it inside your
  own transaction only if holding that lock until commit is fine.

  An invoice that holds money is refused: refund it first, and a refund that takes
  the invoice to zero voids it. Voided with the money on it, the payment would be on
  a document nobody owes anything on, and a new invoice would bill the customer in
  full.

  So is an invoice with a payment under review (`Invoice.payment_under_review?/1`:
  a payment held for an admin, or a charge that may have gone through):
  `{:error, :payment_under_review}`, and its checkout is left alone. Voided, it
  would be out of the way of a new invoice for the same money, and a subscription
  period would be billed and charged again. Pass `void_under_review: true` once the
  payment has been checked at the provider. While a charge may still be running, or
  Stripe is still to be asked about one again, that is refused too:
  `{:error, :subscription_busy}`.

  ## An open checkout is closed first

  An invoice with a hosted checkout session recorded on it (`metadata["checkout"]`,
  written by `create_checkout_session/3`) that is not marked closed has
  that session closed at its provider BEFORE the void
  (`Providers.expire_checkout_session/2`), so the customer cannot pay a void invoice
  through a link they still hold. The provider call is made before the invoice row
  is locked, never under the lock. Then:

  - closed (or already expired at the provider): the invoice is voided, and the
    session is marked closed on it (`"closed_at"`, `"closed_reason" => "voided"`);
  - the customer has already paid through it: `{:error, :checkout_completed}` and
    nothing changes - the payment is on its way to the ledger;
  - a provider that cannot close sessions (no `expire_checkout_session/1`): voided
    as before; a payment that still lands is kept on the void trail for a refund;
  - the provider could not say (unreachable, refused, switched off or gone):
    `{:error, {:checkout_not_closed, reason}}` and nothing changes, since the link
    would still take money.
    `close_checkout: false` voids anyway, as before this check existed.

  A void that is refused after the provider confirmed one of several sessions closed
  records that one as closed (`"closed_reason" => "void_refused"`), so its dead page is
  not handed out again.

  Every session still recorded without `"closed_at"` is asked about, past its expiry
  too: one paid before it expired may not have been reported yet. Three days past its
  expiry with no answer, the invoice is flagged and the void refuses with
  `:payment_under_review` (`void_under_review: true` voids it). A session opened while
  these were being closed is closed too (up to three rounds; after that
  `{:error, :checkout_reopened}`).

  Returns `{:ok, invoice}` with `:order` and `:user` loaded (as `send_invoice/2`
  does; the `{:invoice_voided, invoice}` event carries the same),
  `{:error, :invoice_not_voidable}`, `{:error, :invoice_has_payments}`,
  `{:error, :payment_under_review}`, `{:error, :subscription_busy}`,
  `{:error, :checkout_completed}`, `{:error, {:checkout_not_closed, reason}}`,
  `{:error, :invoice_trashed}` for an invoice in the trash, `{:error, :invoice_not_found}` when the invoice is gone, or
  `{:error, changeset}`. Refusals are returned, not rolled
  back, so a transaction of the caller's stays usable.
  """
  def void_invoice(%Invoice{} = invoice, reason \\ nil, opts \\ []) do
    case void_closing_checkout(invoice, reason, opts, 3) do
      {:ok, voided_invoice} ->
        voided_invoice = ensure_preloaded(voided_invoice, [:order, :user])
        Events.broadcast_invoice_voided(voided_invoice)
        {:ok, voided_invoice}

      error ->
        error
    end
  end

  # Closes the open checkout session (outside any lock), then voids under the
  # lock - provided no other session was opened in between, which goes round again.
  defp void_closing_checkout(invoice, reason, opts, rounds) do
    with {:ok, handled} <- close_open_checkout(invoice, opts) do
      # A transaction so the durable event commits with the void.
      void = fn ->
        LockWait.limit(repo())
        void_locked_invoice(invoice, reason, opts, handled)
      end

      case unwrap_transaction(void) do
        {:error, :checkout_reopened} when rounds > 1 ->
          void_closing_checkout(invoice, reason, opts, rounds - 1)

        {:error, _} = refusal ->
          CheckoutClosing.keep_closed(invoice.uuid, handled)
          refusal

        voided ->
          voided
      end
    end
  end

  # `{:ok, %{session_id => :closed | :left_open}}` for the sessions dealt with, or the
  # refusal.
  defp close_open_checkout(%Invoice{uuid: uuid}, opts) do
    with true <- Keyword.get(opts, :close_checkout, true),
         %Invoice{} = stored <- repo().get(Invoice, uuid),
         true <- Invoice.voidable?(stored),
         # A part-paid invoice is refused under the lock below; its customer's
         # checkout for the rest must not be closed by a void that cannot happen.
         false <- Decimal.positive?(stored.paid_amount || Decimal.new(0)),
         # Nor one a payment under review, or a charge still under way, refuses.
         false <- refused_for_review?(stored, opts),
         false <- charge_under_way?(stored) do
      CheckoutClosing.before_void(stored, Keyword.get(opts, :void_under_review, false))
    else
      _ -> {:ok, %{}}
    end
  end

  # A payment held for an admin, or a charge that may have gone through: voided, the
  # invoice is out of the way of a new one, and the money would be taken again.
  defp refused_for_review?(%Invoice{} = invoice, opts),
    do:
      not Keyword.get(opts, :void_under_review, false) and Invoice.payment_under_review?(invoice)

  # A charge that may still be running, or a request still to be repeated: voided now,
  # the period would be billed and charged again while that one can still take the money.
  defp charge_under_way?(%Invoice{} = invoice),
    do: SubscriptionCharge.charge_in_progress?(Invoice.payment_uncertain(invoice))

  # The checkout session recorded on an invoice, while it can still be paid: not
  # closed by billing and not past the expiry the provider gave it.
  @doc false
  def open_checkout(%{"checkout" => %{"provider_session_id" => id} = checkout})
      when is_binary(id) do
    cond do
      checkout["closed_at"] -> nil
      expired_checkout?(checkout["expires_at"]) -> nil
      true -> checkout
    end
  end

  def open_checkout(_metadata), do: nil

  defp expired_checkout?(expires_at) when is_binary(expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, at, _} -> DateTime.compare(at, UtilsDate.utc_now()) != :gt
      _ -> false
    end
  end

  defp expired_checkout?(_), do: false

  defp void_locked_invoice(invoice, reason, opts, handled) do
    # The caller's struct may be minutes old: a payment recorded since would
    # otherwise be overwritten by the void (status "paid" -> "void" with the
    # money still in the ledger).
    case fetch_locked_invoice(invoice) do
      nil ->
        {:error, :invoice_not_found}

      %Invoice{trashed_at: %DateTime{}} ->
        {:error, :invoice_trashed}

      locked ->
        cond do
          not Invoice.voidable?(locked) -> {:error, :invoice_not_voidable}
          Decimal.positive?(locked.paid_amount) -> {:error, :invoice_has_payments}
          refused_for_review?(locked, opts) -> {:error, :payment_under_review}
          charge_under_way?(locked) -> {:error, :subscription_busy}
          checkout_reopened?(locked, handled, opts) -> {:error, :checkout_reopened}
          true -> void_locked(locked, reason, opts, handled)
        end
    end
  end

  # Another session was recorded after the ones closed above were read.
  defp checkout_reopened?(locked, handled, opts) do
    Keyword.get(opts, :close_checkout, true) and
      Enum.any?(
        CheckoutClosing.unclosed(locked.metadata),
        &(not Map.has_key?(handled, &1["provider_session_id"]))
      )
  end

  defp void_locked(%Invoice{} = locked, reason, opts, handled) do
    trail = %{
      "reason" => normalize_reason(reason),
      "by_uuid" => opts[:actor_uuid],
      "at" => now_iso()
    }

    metadata =
      (locked.metadata || %{})
      |> Map.put("void", trail)
      |> mark_checkout_closed_in(handled)

    locked
    |> Invoice.status_changeset("void")
    |> Ecto.Changeset.put_change(:metadata, metadata)
    |> repo().update()
    |> case do
      {:ok, voided} ->
        InvoiceEvents.enqueue(:voided, voided)
        {:ok, voided}

      error ->
        error
    end
  end

  defp mark_checkout_closed_in(metadata, handled) do
    Enum.reduce(handled, metadata, fn
      {session_id, :closed}, acc -> close_checkout_entry(acc, session_id, "voided")
      _left_open, acc -> acc
    end)
  end

  defp close_checkout_entry(metadata, session_id, closed_reason),
    do:
      CheckoutClosing.update_record(
        metadata,
        session_id,
        &CheckoutClosing.closed(&1, closed_reason)
      )

  @doc false
  # The provider reports a checkout session it closed on its own (expired): the
  # recorded session of that id (the current one or an earlier one) is marked closed so
  # that nothing tries to close it or send a customer to it again. Returns `:ok` -
  # an invoice that is gone, or holds no such session, is left alone.
  def mark_checkout_session_closed(invoice_uuid, session_id, closed_reason)
      when is_binary(session_id) do
    if is_binary(invoice_uuid) and UUIDUtils.valid?(invoice_uuid) do
      unwrap_transaction(fn ->
        LockWait.limit(repo())

        with %Invoice{metadata: metadata} = locked <-
               fetch_locked_invoice(%Invoice{uuid: invoice_uuid}),
             stored = metadata || %{},
             updated when updated != stored <-
               close_checkout_entry(stored, session_id, closed_reason) do
          locked |> Ecto.Changeset.change(metadata: updated) |> repo().update()
        end
      end)

      # The delayed payment of a session the customer completed failed: the invoice
      # waiting on it waits no longer.
      if closed_reason == "payment_failed",
        do: CheckoutClosing.payment_failed(invoice_uuid, session_id)
    end

    :ok
  end

  def mark_checkout_session_closed(_invoice_uuid, _session_id, _closed_reason), do: :ok

  @doc false
  # The provider's own word that a checkout session expired: nothing was taken through
  # it. Its record is marked, and a wait that no answer about it put on the invoice
  # (`:checkout_unanswered`) ends once no other session is open or unaccounted for.
  # `metadata["payment_uncertain_lifted"]` keeps that the provider ended it, not an
  # admin, and what follows is what follows "no payment was taken". `{:lifted, before,
  # after}` then (`after` is void for an ended subscription), `:ok` otherwise.
  def checkout_session_expired(invoice_uuid, session_id) when is_binary(session_id) do
    with true <- is_binary(invoice_uuid) and UUIDUtils.valid?(invoice_uuid),
         {:lifted, invoice} <-
           unwrap_transaction(fn ->
             LockWait.limit(repo())
             expire_locked_session(invoice_uuid, session_id)
           end) do
      {:lifted, invoice, retry_or_void(invoice)}
    else
      _ -> :ok
    end
  end

  def checkout_session_expired(_invoice_uuid, _session_id), do: :ok

  defp expire_locked_session(invoice_uuid, session_id) do
    with %Invoice{} = locked <- fetch_locked_invoice(%Invoice{uuid: invoice_uuid}),
         {:ok, metadata} <- CheckoutClosing.expire_record(locked.metadata, session_id) do
      flag = Invoice.payment_uncertain(locked)

      lifted? =
        CheckoutClosing.unanswered?(flag) and CheckoutClosing.nothing_awaited?(metadata)

      metadata = if lifted?, do: lifted_by_provider(metadata, flag, session_id), else: metadata
      stored = locked |> Ecto.Changeset.change(metadata: metadata) |> repo().update!()

      if lifted?, do: {:lifted, stored}, else: :kept
    end
  end

  defp lifted_by_provider(metadata, flag, session_id) do
    metadata
    |> flag_cleared(flag)
    |> Map.put("payment_uncertain_lifted", %{
      "by" => "provider",
      "reason" => "checkout_expired",
      "provider" => flag["provider"],
      "session_id" => session_id,
      "at" => now_iso()
    })
  end

  @doc """
  Keeps, on a void invoice, a provider charge that arrived after the void.

  The money is NOT booked on the invoice. It is appended to
  `metadata["void"]["payments_after_void"]` as `"provider"`, `"charge_id"`,
  `"amount"`, `"currency"`, `"event_id"` and `"at"` - ids and amounts only - so
  that the operator can find the charge and refund it at the provider. An
  event or charge id already on the list is not added again, nor is a charge
  that is on the invoice's ledger (it was booked, and refunded).

  `charge` is a map with the keys `:provider`, `:charge_id`, `:amount`,
  `:currency` and `:event_id`, and optionally `:payment_intent_id` (a second
  id for the same payment: either id matches an earlier entry or ledger row,
  and the entry keeps it as `"payment_intent_id"`), and `:amount_inferred` (true when the amount is
  not what the provider reported; the entry then carries `"amount_inferred" =>
  true`). Takes the invoice row lock.

  Returns `{:ok, invoice}` for a charge that was added,
  `{:ok, :already_recorded}` for one that was not (see above),
  `{:error, :invoice_not_void}` when the stored invoice is not void, or
  `{:error, :invoice_not_found}`. Refusals are returned, not rolled back.
  """
  def record_payment_after_void(%Invoice{} = invoice, charge) when is_map(charge) do
    unwrap_transaction(fn ->
      case fetch_locked_invoice(invoice) do
        nil -> {:error, :invoice_not_found}
        %Invoice{status: "void"} = locked -> append_charge_after_void(locked, charge)
        %Invoice{} -> {:error, :invoice_not_void}
      end
    end)
  end

  defp append_charge_after_void(locked, charge) do
    metadata = locked.metadata || %{}
    trail = if is_map(metadata["void"]), do: metadata["void"], else: %{}
    entries = Map.get(trail, "payments_after_void", [])

    if charge_recorded?(entries, charge) or charge_in_ledger?(locked, charge) do
      {:ok, :already_recorded}
    else
      entry = %{
        "provider" => charge[:provider] && to_string(charge[:provider]),
        "charge_id" => charge[:charge_id] && to_string(charge[:charge_id]),
        "amount" => charge_amount(charge[:amount]),
        "currency" => charge[:currency],
        "event_id" => charge[:event_id],
        "at" => now_iso()
      }

      # Only when the amount is the invoice's balance, not what the provider reported.
      entry =
        if charge[:amount_inferred], do: Map.put(entry, "amount_inferred", true), else: entry

      entry = maybe_put_payment_intent_id(entry, charge)

      trail = Map.put(trail, "payments_after_void", entries ++ [entry])

      locked
      |> Ecto.Changeset.change(metadata: Map.put(metadata, "void", trail))
      |> repo().update()
    end
  end

  @unbooked_reasons ~w(currency_mismatch second_payment exceeds_remaining not_recorded)

  @doc """
  Keeps on the invoice a provider payment that was NOT booked, for an admin to deal
  with: refund it at the provider, or book it by hand.

  `reason` is `"currency_mismatch"` (the provider took another currency than the
  invoice's), `"second_payment"` (the invoice was already paid by another payment),
  `"exceeds_remaining"` (more than was left to pay) or `"not_recorded"` (the money was
  taken and the ledger write failed). The entry goes to
  `metadata["unbooked_payments"]` with `"provider"`, `"charge_id"`, `"amount"`,
  `"currency"`, `"event_id"`, `"reason"` and `"at"` (ids and amounts only), and
  `"amount_minor"` when the provider reported the amount in minor units. `charge`
  takes the keys of `record_payment_after_void/2`, plus `:amount_minor` and
  `:session_id` (the checkout session it was paid through; not stored).

  An open checkout session of the invoice is closed after the entry is committed
  (`CheckoutClosing`): the customer has paid something already. A close that fails
  takes nothing back.

  Nothing is refunded and nothing is booked. An event or charge id already on the
  list, or a charge on the invoice's ledger, is not added again. Takes the invoice
  row lock, in its own transaction: call it outside any transaction that may roll
  back, or the trail goes with it.

  Returns `{:ok, invoice}` for an entry added, `{:ok, :already_recorded}`, or
  `{:error, :invoice_not_found}`.
  """
  def record_unbooked_payment(%Invoice{} = invoice, charge, reason)
      when is_map(charge) and reason in @unbooked_reasons do
    result =
      unwrap_transaction(fn ->
        case fetch_locked_invoice(invoice) do
          nil -> {:error, :invoice_not_found}
          %Invoice{} = locked -> append_unbooked_payment(locked, charge, reason)
        end
      end)

    with {:ok, %Invoice{uuid: uuid}} <- result,
         do: CheckoutClosing.after_hold(uuid, charge)

    result
  end

  defp append_unbooked_payment(locked, charge, reason) do
    metadata = locked.metadata || %{}
    entries = Invoice.unbooked_payments(locked)

    if charge_recorded?(entries, charge) or charge_in_ledger?(locked, charge) do
      {:ok, :already_recorded}
    else
      entry =
        %{
          "provider" => charge[:provider] && to_string(charge[:provider]),
          "charge_id" => charge[:charge_id] && to_string(charge[:charge_id]),
          "amount" => charge_amount(charge[:amount]),
          "currency" => charge[:currency] && String.upcase(to_string(charge[:currency])),
          "event_id" => charge[:event_id],
          "reason" => reason,
          "at" => now_iso()
        }
        |> maybe_put_amount_minor(charge[:amount_minor])
        |> maybe_put_payment_intent_id(charge)

      entry =
        if charge[:amount_inferred], do: Map.put(entry, "amount_inferred", true), else: entry

      locked
      |> Ecto.Changeset.change(
        metadata: Map.put(metadata, "unbooked_payments", entries ++ [entry])
      )
      |> repo().update()
    end
  end

  defp maybe_put_amount_minor(entry, minor) when is_integer(minor),
    do: Map.put(entry, "amount_minor", minor)

  defp maybe_put_amount_minor(entry, _minor), do: entry

  @doc """
  Marks an unbooked payment (`Invoice.unbooked_payments/1`, by its position in that
  list) as dealt with: the admin refunded it at the provider or booked it by hand.
  The entry stays on the invoice, with `"resolved_at"` and `"resolved_by_uuid"`.
  While a held payment is open, the invoice offers no payment (see
  `Invoice.payment_under_review?/1`). When none is left open on the invoice of a past
  due subscription's current period, a dunning retry is queued: it charges an unpaid
  invoice again, and moves a paid one to the next period.

  Returns `{:ok, invoice}`, `{:error, :not_found}` (no such entry, or the invoice is
  gone) or `{:error, :already_recorded}` (it was resolved before).
  """
  def resolve_unbooked_payment(%Invoice{} = invoice, index, opts \\ []) when is_integer(index) do
    with {:ok, stored} <- mark_unbooked_resolved(invoice, index, opts) do
      _ = if not Invoice.payment_under_review?(stored), do: queue_retry_after_check(stored)
      {:ok, stored}
    end
  end

  defp mark_unbooked_resolved(invoice, index, opts) do
    unwrap_transaction(fn ->
      LockWait.limit(repo())

      with %Invoice{} = locked <- fetch_locked_invoice(invoice),
           entries = Invoice.unbooked_payments(locked),
           %{} = entry <- index >= 0 && Enum.at(entries, index) do
        if is_binary(entry["resolved_at"]) do
          {:error, :already_recorded}
        else
          resolved =
            Map.merge(entry, %{
              "resolved_at" => now_iso(),
              "resolved_by_uuid" => opts[:actor_uuid]
            })

          locked
          |> Ecto.Changeset.change(
            metadata:
              Map.put(
                locked.metadata || %{},
                "unbooked_payments",
                List.replace_at(entries, index, resolved)
              )
          )
          |> repo().update()
        end
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  @doc """
  Clears `metadata["payment_uncertain"]` (`Invoice.payment_uncertain/1`): an admin
  checked at the provider that the last charge took no money, so the invoice can be
  charged or paid again. Takes the invoice row lock.

  The check is about the charge `invoice` shows: when another one became uncertain
  since it was read, nothing is cleared and `{:error, :payment_uncertain}` is
  returned. A flag that is already gone is no error.

  Returns `{:ok, invoice}`, `{:error, :payment_uncertain}` or `{:error, :not_found}`.
  """
  def clear_payment_uncertain(%Invoice{} = invoice) do
    with {:ok, {_cleared?, stored}} <- take_payment_uncertain(invoice), do: {:ok, stored}
  end

  # Also says whether there was a flag to clear.
  defp take_payment_uncertain(%Invoice{} = invoice) do
    checked = Invoice.payment_uncertain(invoice)

    unwrap_transaction(fn ->
      LockWait.limit(repo())

      with %Invoice{} = locked <- fetch_locked_invoice(invoice),
           {:flag, %{} = flag} when flag == checked <-
             {:flag, Invoice.payment_uncertain(locked)},
           # The charge it was made for may still be running.
           false <- SubscriptionCharge.charge_in_progress?(flag),
           {:ok, cleared} <-
             locked
             |> Ecto.Changeset.change(metadata: flag_cleared(locked.metadata, flag))
             |> repo().update() do
        {:ok, {true, cleared}}
      else
        nil -> {:error, :not_found}
        {:flag, nil} -> {:ok, {false, repo().reload!(invoice)}}
        {:flag, _newer} -> {:error, :payment_uncertain}
        true -> {:error, :subscription_busy}
        {:error, _changeset} = error -> error
      end
    end)
  end

  defp flag_cleared(metadata, flag) do
    metadata = metadata |> Map.delete("payment_uncertain") |> spend_charge_key(flag)

    if CheckoutClosing.waits_for_checkout?(flag),
      do: CheckoutClosing.settled(metadata),
      else: metadata
  end

  # The request of this mark was sent to Stripe, which may still hold its answer under
  # that key: the next charge of the invoice gets a key of its own.
  defp spend_charge_key(metadata, %{"request" => %{}}),
    do: Map.update(metadata, "charge_keys_spent", 1, &(&1 + 1))

  defp spend_charge_key(metadata, _flag), do: metadata

  @doc """
  What an admin does after checking at the provider that a charge flagged
  `payment_uncertain` took no money: clears the flag (`clear_payment_uncertain/1`)
  and, when the invoice is the current period's of a past-due subscription, queues a
  dunning retry now. That retry follows the usual rules (attempts, grace period).
  When the money WAS taken, record the payment on the invoice instead. A flag that was
  already cleared queues nothing.

  An ended subscription is owed nothing for the period, so its invoice is voided here,
  as ending the subscription voids it; the invoice returned is the voided one. A void
  that is refused (a payment held on it) leaves the invoice as it is.

  A flag that waited for a checkout session also needs that session's page to take no
  more money: the sessions that can still be paid are closed at the provider first. One
  that turns out paid flags the invoice again, and while the provider does not answer
  for one the confirmation is refused with `{:error, {:checkout_still_open, until}}`
  (`until`: when the page expires; after that it is accepted without the provider).

  Returns what `clear_payment_uncertain/1` does, or that refusal.
  """
  def confirm_no_payment_taken(%Invoice{} = invoice) do
    with {:ok, paid} <- close_checked_checkouts(invoice),
         {:ok, {cleared?, stored}} <- take_payment_uncertain(invoice) do
      stored = if cleared?, do: flag_paid_checkouts(stored, paid), else: stored
      # One that turned out paid after all has flagged it again: nothing to retry.
      stored =
        if cleared? and !Invoice.payment_uncertain(stored),
          do: retry_or_void(stored),
          else: stored

      {:ok, stored}
    end
  end

  # The admin checked the provider for a checkout session: its page must take no more
  # money either before that is believed.
  defp close_checked_checkouts(%Invoice{} = invoice) do
    with true <- CheckoutClosing.waits_for_checkout?(Invoice.payment_uncertain(invoice)),
         %Invoice{} = stored <- repo().get(Invoice, invoice.uuid) do
      CheckoutClosing.before_no_payment(stored)
    else
      _ -> {:ok, []}
    end
  end

  defp flag_paid_checkouts(stored, []), do: stored

  defp flag_paid_checkouts(%Invoice{uuid: uuid} = stored, paid) do
    CheckoutClosing.flag_paid(uuid, paid)
    repo().get(Invoice, uuid) || stored
  end

  @doc false
  # The provider's own word that the payment of a completed session failed: the flag
  # that waited for it goes, and the retry follows.
  def release_failed_checkout(%Invoice{} = invoice) do
    with {:ok, {true, stored}} <- take_payment_uncertain(invoice),
         do: queue_retry_after_check(stored)

    :ok
  end

  # Nothing is charged for an ended subscription, and nothing is to be paid to it.
  defp retry_or_void(%Invoice{subscription_uuid: uuid} = invoice) when is_binary(uuid) do
    case repo().get(PhoenixKitBilling.Subscription, uuid) do
      %{status: "cancelled"} ->
        void_of_ended_subscription(invoice)

      _ ->
        _ = queue_retry_after_check(invoice)
        invoice
    end
  end

  defp retry_or_void(invoice), do: invoice

  # Voided already, by a full refund: nothing left to do, and nothing to warn about.
  defp void_of_ended_subscription(%Invoice{status: "void"} = invoice), do: invoice

  defp void_of_ended_subscription(%Invoice{} = invoice) do
    case void_invoice(invoice, "Subscription ended") do
      {:ok, voided} ->
        voided

      {:error, reason} ->
        Logger.warning(
          "Invoice #{invoice.invoice_number} left open on ended subscription " <>
            "#{invoice.subscription_uuid}: #{brief(reason)}"
        )

        invoice
    end
  end

  defp queue_retry_after_check(%Invoice{subscription_uuid: uuid, metadata: metadata})
       when is_binary(uuid) do
    with %PhoenixKitBilling.Subscription{status: "past_due"} = subscription <-
           repo().get(PhoenixKitBilling.Subscription, uuid),
         period_end when is_binary(period_end) <- (metadata || %{})["period_end"],
         true <- period_end == DateTime.to_iso8601(subscription.current_period_end) do
      %{subscription_uuid: uuid, period_end: period_end}
      |> SubscriptionDunningWorker.new(
        unique: [period: 3600, keys: [:subscription_uuid, :period_end], states: [:available]]
      )
      |> Oban.insert()
    end
  end

  defp queue_retry_after_check(_invoice), do: :ok

  @doc false
  # Inside the charge's transaction, on its locked invoice: the charge may have gone
  # through, so nothing charges or offers to pay this invoice until an admin checked.
  def put_payment_uncertain(%Invoice{} = locked, provider, reason) do
    flag = %{
      # Which charge this is: an admin clears the one they checked, not a later one.
      "id" => UUIDv7.generate(),
      "provider" => to_string(provider),
      "reason" => reason |> inspect() |> String.slice(0, 200),
      "at" => now_iso()
    }

    locked
    |> Ecto.Changeset.change(metadata: Map.put(locked.metadata || %{}, "payment_uncertain", flag))
    |> repo().update()
  end

  # The same event, or the same charge reported by another event. A payment is
  # known by its charge id and its payment-intent id; either one matches.
  defp charge_recorded?(entries, charge) do
    event_id = charge[:event_id]
    ids = charge_ids(charge)

    Enum.any?(entries, fn entry ->
      (event_id != nil and entry["event_id"] == event_id) or
        Enum.any?([entry["charge_id"], entry["payment_intent_id"]], &(&1 != nil and &1 in ids))
    end)
  end

  # A charge that was booked on the invoice (and then refunded in full, which
  # voids it) is not "money received after the void". The ledger row carries
  # the id it was booked under, and the webhook payload or the `ChargeResult` it
  # came from (whose `id` was Razorpay's only trace before the row had one).
  defp charge_in_ledger?(%Invoice{uuid: uuid}, charge) do
    case charge_ids(charge) do
      [] ->
        false

      ids ->
        repo().exists?(
          from(t in Transaction,
            where:
              t.invoice_uuid == ^uuid and
                (t.provider_transaction_id in ^ids or
                   fragment("?->>'payment_intent_id'", t.provider_data) in ^ids or
                   fragment("?->>'charge_id'", t.provider_data) in ^ids or
                   fragment("?->>'id'", t.provider_data) in ^ids or
                   fragment("?->'metadata'->>'payment_intent_id'", t.provider_data) in ^ids)
          )
        )
    end
  end

  defp charge_ids(charge) do
    [charge[:charge_id], charge[:payment_intent_id]]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  # Kept on the trail only when it is a second id for the same payment.
  defp maybe_put_payment_intent_id(entry, charge) do
    intent_id = charge[:payment_intent_id]

    if intent_id == nil or to_string(intent_id) == entry["charge_id"] do
      entry
    else
      Map.put(entry, "payment_intent_id", to_string(intent_id))
    end
  end

  defp charge_amount(%Decimal{} = amount), do: Decimal.to_string(amount, :normal)
  defp charge_amount(nil), do: nil
  defp charge_amount(amount), do: to_string(amount)

  @reason_max_length 500

  @doc """
  The longest reason `void_invoice/3`, `cancel_order/3`, `reinstate_order/3` and
  `trash_order/2` keep; longer ones are cut.
  """
  def reason_max_length, do: @reason_max_length

  @doc false
  # A free-text reason as typed in a form: surrounding whitespace is noise, a
  # blank one means no reason was given, and a runaway one is cut.
  def normalize_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, @reason_max_length)
    end
  end

  def normalize_reason(_), do: nil

  @doc """
  Generates a receipt for an invoice.

  Receipts can be generated:
  - When invoice is fully paid (status: "paid")
  - When invoice has any payment (paid_amount > 0) - partial receipt

  Receipt status:
  - "paid" - fully paid
  - "partially_paid" - partial payment received
  - "refunded" - fully refunded after payment

  Returns `{:error, :receipt_already_generated}` or `{:error, :no_payments}`
  when there is nothing to issue. Two concurrent calls on one invoice issue one
  receipt: the second finds it on the locked row.

  Takes the invoice row lock, then a receipt number. #{@numbering_note}
  A refusal (`:receipt_already_generated`, `:no_payments`) writes nothing and
  leaves your transaction usable; any other error aborts it.
  """
  def generate_receipt(%Invoice{} = invoice) do
    # The caller's struct settles the common refusals without a transaction;
    # the locked row below settles the race.
    case receipt_blocker(invoice) do
      nil -> issue_receipt(invoice)
      reason -> {:error, reason}
    end
  end

  defp receipt_blocker(%Invoice{} = invoice) do
    cond do
      # Already has a receipt
      not is_nil(invoice.receipt_number) ->
        :receipt_already_generated

      # No payments yet
      is_nil(invoice.paid_amount) or Decimal.eq?(invoice.paid_amount, Decimal.new(0)) ->
        :no_payments

      true ->
        nil
    end
  end

  defp issue_receipt(%Invoice{} = invoice) do
    config = get_config()

    # Invoice row first, then the counter: the order mark_invoice_paid/2 and
    # record_payment/3 take them in, so the two cannot deadlock. Everything
    # below is read from the locked row, not from the caller's struct.
    repo().transaction(fn ->
      locked = lock_invoice_for_update(invoice)

      # Nothing has been written yet, so a refusal ends the transaction
      # without rolling it back: a caller's own transaction carries on.
      case receipt_blocker(locked) do
        nil ->
          receipt_number = next_number("receipt", config.receipt_prefix, current_year())

          locked
          |> Ecto.Changeset.change(%{
            receipt_number: receipt_number,
            receipt_generated_at: UtilsDate.utc_now(),
            receipt_data: build_receipt_data(locked)
          })
          |> repo().update()
          |> case do
            {:ok, updated} -> {:issued, updated}
            {:error, changeset} -> repo().rollback(changeset)
          end

        reason ->
          {:refused, reason}
      end
    end)
    |> case do
      {:ok, {:issued, updated}} -> {:ok, updated}
      {:ok, {:refused, reason}} -> {:error, reason}
      error -> error
    end
  end

  defp build_receipt_data(invoice) do
    receipt_status = calculate_receipt_status(invoice)

    %{
      "invoice_number" => invoice.invoice_number,
      "total" => Decimal.to_string(invoice.total),
      "paid_amount" => Decimal.to_string(invoice.paid_amount || Decimal.new(0)),
      "currency" => invoice.currency,
      "paid_at" => if(invoice.paid_at, do: DateTime.to_iso8601(invoice.paid_at), else: nil),
      "billing_details" => invoice.billing_details,
      "status" => receipt_status
    }
  end

  @doc """
  Calculates the current receipt status based on invoice state and transactions.
  """
  def calculate_receipt_status(invoice, transactions \\ nil) do
    # Get transactions if not provided
    transactions = transactions || list_invoice_transactions(invoice.uuid)

    total_refunded =
      transactions
      |> Enum.filter(&Decimal.negative?(&1.amount))
      |> Enum.map(& &1.amount)
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
      |> Decimal.abs()

    # `paid_amount` is the ledger's net: the refunds are already taken off it.
    # So the invoice is refunded when refunds left nothing of what was paid.
    paid_amount = invoice.paid_amount || Decimal.new(0)

    cond do
      # Fully refunded
      Decimal.gt?(total_refunded, Decimal.new(0)) and
          not Decimal.gt?(paid_amount, Decimal.new(0)) ->
        "refunded"

      # Fully paid
      invoice.status == "paid" or Decimal.gte?(paid_amount, invoice.total) ->
        "paid"

      # Partially paid
      Decimal.gt?(paid_amount, Decimal.new(0)) ->
        "partially_paid"

      # No payment
      true ->
        "unpaid"
    end
  end

  @doc """
  Updates the receipt status based on current invoice state.
  Call this after refunds to update the receipt status.
  """
  def update_receipt_status(%Invoice{} = invoice) do
    if invoice.receipt_number do
      current_receipt_data = invoice.receipt_data || %{}
      new_status = calculate_receipt_status(invoice)

      updated_receipt_data = Map.put(current_receipt_data, "status", new_status)

      invoice
      |> Ecto.Changeset.change(%{receipt_data: updated_receipt_data})
      |> repo().update()
    else
      {:ok, invoice}
    end
  end

  @doc """
  Moves every sent invoice whose due date has passed to `overdue`; trashed invoices
  are left alone. The daily renewal run (`Workers.SubscriptionRenewalWorker`) calls
  it while billing is enabled. Returns `{:ok, count}`.
  """
  def mark_overdue_invoices do
    today = Date.utc_today()

    # A charge holds its invoice locked for as long as the provider takes: stepped
    # over, or one of them would fail the whole day's update.
    due =
      Invoice
      |> not_trashed()
      |> where([i], i.status == "sent" and i.due_date < ^today)
      |> lock("FOR UPDATE SKIP LOCKED")
      |> select([i], i.uuid)

    {count, _} =
      Invoice
      |> where([i], i.uuid in subquery(due))
      |> repo().update_all(set: [status: "overdue", updated_at: UtilsDate.utc_now()])

    if count > 0, do: Logger.info("[Billing] #{count} invoice(s) marked overdue")

    {:ok, count}
  end

  defp apply_invoice_filters(query, filters) do
    query = scope_trashed(query, trashed_option(filters))

    Enum.reduce(filters, query, fn
      {:status, status}, q when is_binary(status) ->
        where(q, [i], i.status == ^status)

      {:statuses, statuses}, q when is_list(statuses) ->
        where(q, [i], i.status in ^statuses)

      {:from_date, date}, q ->
        where(q, [i], i.inserted_at >= ^date)

      {:to_date, date}, q ->
        where(q, [i], i.inserted_at <= ^date)

      {:overdue, true}, q ->
        today = Date.utc_today()
        where(q, [i], i.status in ["sent", "overdue"] and i.due_date < ^today)

      {:limit, n}, q when is_integer(n) and n > 0 ->
        limit(q, ^n)

      _, q ->
        q
    end)
  end

  # ============================================
  # NUMBER GENERATION
  # ============================================

  # The trailing digits of a number shaped `PREFIX-YEAR-NNNN`, as an integer;
  # NULL when the number does not end that way.
  defmacrop number_suffix(column, pattern) do
    quote do
      type(
        fragment(
          "CAST(substring(? from ?) AS bigint)",
          unquote(column),
          type(unquote(pattern), :string)
        ),
        :integer
      )
    end
  end

  # Read once per public operation and passed down, so a retry that crosses
  # midnight on 31 December cannot draw a number of the new year for a row
  # started in the old one.
  #
  # `:number_clock` is an internal, test-only key: the module whose `utc_today/0`
  # dates a number, to pin the date a test runs on. Hosts leave it unset.
  defp current_year,
    do: Application.get_env(:phoenix_kit_billing, :number_clock, Date).utc_today().year

  # Numbers come from `phoenix_kit_billing_number_sequences`: one counter per
  # (scope, year), not per prefix, so changing a prefix mid-year carries the
  # sequence on. They used to be `count(rows of the year) + 1`, which hands out
  # a taken number once any row but the last is deleted - and again and again,
  # as the count no longer grows - and the same number to two concurrent calls.
  #
  # MUST run inside the transaction that inserts the row using the number. The
  # counter row stays locked until that transaction ends, so concurrent creates
  # queue up, a rolled-back insert gives its number back (no gap), and a
  # deleted row never frees one. A caller that supplied a number takes none.
  defp next_number(scope, prefix, year) do
    sequence = next_sequence(scope, prefix, year)
    "#{prefix}-#{year}-#{String.pad_leading(to_string(sequence), 4, "0")}"
  end

  # Inserts what `build` makes, with a number. `build.(nil)` is the record as
  # the caller described it - a generated number is not needed to judge it - and
  # `build.(number)` the one to insert.
  #
  # Validated first: a changeset that fails is returned as it is (with the
  # action a form needs to show it), without a transaction and without taking a
  # number, so a caller's own transaction carries on. Only a valid one opens the
  # transaction in which the number is taken (or, for a number the caller
  # supplied, the counter is lifted past it - see `raise_sequence_floor/4`) and
  # the row inserted.
  #
  # `field` is the column of the number, which has a unique index.
  defp insert_numbered(build, scope, prefix, field, source, opts \\ []) do
    year = current_year()
    guard = Keyword.get(opts, :guard, fn -> :ok end)
    other_numbers = Keyword.get(opts, :other_numbers, [])

    case build.(nil) do
      %Ecto.Changeset{valid?: false} = invalid ->
        {:error, %{invalid | action: :insert}}

      _valid ->
        result =
          repo().transaction(fn ->
            # `guard` runs before anything is written or numbered, so a refusal
            # is a value and leaves a caller's transaction usable.
            case guarded_build(guard.(), build) do
              {:ok, build} ->
                insert_with_source(build, scope, prefix, field, source, other_numbers, year)

              {:error, reason} ->
                {:refused, reason}
            end
          end)

        case result do
          {:ok, {:inserted, record}} -> {:ok, record}
          {:ok, {:exhausted, changeset}} -> {:error, changeset}
          {:ok, {:refused, reason}} -> {:error, reason}
          {:error, _changeset} = error -> error
        end
    end
  end

  # A guard answers `:ok`, a refusal, or `{:ok, amend}`: what it read under its
  # lock, to put on every row built.
  defp guarded_build(:ok, build), do: {:ok, build}
  defp guarded_build({:ok, amend}, build), do: {:ok, fn number -> amend.(build.(number)) end}
  defp guarded_build({:error, _reason} = refusal, _build), do: refusal

  # Inside `insert_numbered/6`'s transaction.
  defp insert_with_source(build, scope, prefix, field, source, other_numbers, year) do
    inserted =
      case source do
        :generate ->
          insert_with_number(build, scope, prefix, field, year)

        {:supplied, supplied} ->
          raise_sequence_floor(scope, prefix, year, supplied)
          build.(supplied) |> repo().insert()
      end

    case inserted do
      {:ok, record} ->
        raise_record_sequence_floors(record, other_numbers, year)
        {:inserted, record}

      # A run of taken numbers: nothing is wrong with what is inserted,
      # so the counter keeps the progress it made past them.
      {:exhausted, changeset} ->
        {:exhausted, changeset}

      {:error, changeset} ->
        repo().rollback(changeset)
    end
  end

  # Imported invoices may already carry a receipt number. Lift its counter in
  # the same transaction, after the invoice one, so a later payment cannot
  # issue that receipt number again.
  defp raise_record_sequence_floors(record, numbers, year) do
    for {field, scope} <- numbers,
        number = Map.fetch!(record, field),
        is_binary(number) do
      raise_sequence_floor(scope, number_prefix(scope), year, number)
    end
  end

  # Takes a number and inserts what `build` makes with it, inside a transaction.
  # The insert runs in a savepoint: when the number is already taken - by a row
  # made outside the counter, an older node or a person - only the insert is
  # undone, the number stays used up, and the next one is tried, up to
  # `@number_attempts` times. Any other error is returned as it is.
  #
  # The first time a number is found taken, the counter is first lifted past
  # what is known to be taken (`lift_past_taken/4`), so a long run of numbers
  # made outside the counter is stepped over at once, not 20 at a time.
  #
  # Returns `{:ok, record}`, `{:error, changeset}`, or `{:exhausted, changeset}`
  # when every number tried was taken (with an error that says so).
  defp insert_with_number(build, scope, prefix, field, year, attempt \\ 1) do
    number = next_number(scope, prefix, year)

    case build.(number) |> repo().insert(mode: :savepoint) do
      {:ok, record} ->
        {:ok, record}

      {:error, changeset} ->
        cond do
          not number_taken?(changeset, field) ->
            {:error, changeset}

          attempt < @number_attempts ->
            Logger.warning(
              "[Billing] #{scope} number already taken, trying the next " <>
                "(#{attempt}/#{@number_attempts})"
            )

            if attempt == 1, do: lift_past_taken(scope, prefix, year, number)
            insert_with_number(build, scope, prefix, field, year, attempt + 1)

          true ->
            {:exhausted, numbers_taken(changeset, field)}
        end
    end
  end

  # Lifts the counter to the highest number with the configured prefix on the
  # rows of this year. Invoices of a year may also be written before it begins:
  # from those only the unbroken run that starts there, or at the number just
  # found taken when that is higher, is stepped over, so one mistyped number
  # among them does not move the year.
  defp lift_past_taken(scope, prefix, year, taken) do
    pattern = configured_number_pattern(prefix, year)
    highest = highest_number_of_year(scope, year, pattern)
    floor = if scope == "invoice", do: end_of_run(pattern, taken, highest), else: highest
    if floor > 0, do: lift_sequence(scope, prefix, year, floor)
  end

  # The last of the invoice numbers that follow each other from `taken` or
  # `highest` on, whichever is higher, read from every row. Sorted, the numbers of
  # the run keep the distance to their position; after the first gap it grows.
  # `distinct`: `0001` and `00001` are one number.
  defp end_of_run(pattern, taken, highest) do
    [_, digits] = Regex.run(Regex.compile!(pattern), taken)
    first = max(String.to_integer(digits), highest)

    numbers =
      from(i in Invoice, distinct: true, select: %{n: number_suffix(i.invoice_number, ^pattern)})

    placed =
      from(r in subquery(numbers),
        where: r.n >= ^first,
        select: %{n: r.n, distance: r.n - over(row_number(), order_by: r.n)}
      )

    repo().one(from(r in subquery(placed), where: r.distance == ^(first - 1), select: max(r.n))) ||
      first
  end

  # What the changeset says when every number tried was taken, in place of the
  # database's "has already been taken" for the last one.
  defp numbers_taken(%Ecto.Changeset{} = changeset, field) do
    changeset = %{changeset | errors: Keyword.delete(changeset.errors, field)}

    Ecto.Changeset.add_error(
      changeset,
      field,
      "could not be generated: the next #{@number_attempts} generated numbers were already taken"
    )
  end

  defp number_taken?(%Ecto.Changeset{errors: errors}, field) do
    Enum.any?(errors, fn
      {^field, {_message, opts}} -> opts[:constraint] == :unique
      _other -> false
    end)
  end

  # In a transaction that already holds the row: an update that changes a number
  # (`numbers`: field -> scope) lifts the counter past it, then updates; any other
  # update is a plain one. Both run in a savepoint, and the result is returned as
  # a value, so a failed update gives the counter back and does not doom the
  # caller's transaction.
  defp update_numbered_locked(%Ecto.Changeset{valid?: true} = changeset, numbers) do
    year = current_year()

    in_savepoint(fn ->
      Enum.each(number_floors(changeset, numbers), fn {scope, number} ->
        raise_sequence_floor(scope, number_prefix(scope), year, number)
      end)

      repo().update(changeset)
    end)
  end

  defp update_numbered_locked(%Ecto.Changeset{} = changeset, _numbers),
    do: repo().update(changeset)

  # Runs `fun` (which returns `{:ok, _}` or `{:error, _}`) inside a savepoint:
  # on `{:error, _}` everything it wrote - the lifted counter too - is undone,
  # and the error is returned as a value, so the caller's transaction carries on.
  defp in_savepoint(fun) do
    repo().query!("SAVEPOINT pkb_in_savepoint")

    case fun.() do
      {:ok, _} = ok ->
        repo().query!("RELEASE SAVEPOINT pkb_in_savepoint")
        ok

      {:error, _} = error ->
        repo().query!("ROLLBACK TO SAVEPOINT pkb_in_savepoint")
        repo().query!("RELEASE SAVEPOINT pkb_in_savepoint")
        error
    end
  end

  defp number_floors(changeset, numbers) do
    for {field, scope} <- numbers,
        number = Map.get(changeset.changes, field),
        is_binary(number),
        do: {scope, number}
  end

  defp number_prefix("order"), do: setting_or_default("billing_order_prefix", "ORD")
  defp number_prefix("invoice"), do: setting_or_default("billing_invoice_prefix", "INV")
  defp number_prefix("receipt"), do: setting_or_default("billing_receipt_prefix", "RCP")

  defp next_sequence(scope, prefix, year) do
    bump =
      from(s in NumberSequence,
        where: s.scope == ^scope and s.year == ^year,
        update: [
          set: [last_value: fragment("? + 1", s.last_value), updated_at: fragment("now()")]
        ],
        select: s.last_value
      )

    case repo().update_all(bump, []) do
      {1, [value]} ->
        value

      {0, []} ->
        # ON CONFLICT: two callers can both get here, and the second must take
        # the next value, not fail on the first one's row.
        conflict =
          from(s in NumberSequence,
            update: [
              set: [last_value: fragment("? + 1", s.last_value), updated_at: fragment("now()")]
            ]
          )

        insert_sequence(scope, year, sequence_seed(scope, prefix, year) + 1, conflict)
    end
  end

  # A number the caller typed (or changed to) that has this year's shape and the
  # scope's configured prefix lifts the counter to at least its NNNN, without
  # using a value: the counter would otherwise reach it one day. (A number of
  # another shape is not a number this counter would hand out; one that is taken
  # anyway is skipped by `insert_with_number/6`.)
  defp raise_sequence_floor(scope, prefix, year, number) when is_binary(number) do
    pattern = Regex.compile!(configured_number_pattern(prefix, year))

    case Regex.run(pattern, number) do
      [_, digits] -> lift_sequence(scope, prefix, year, String.to_integer(digits))
      nil -> :ok
    end
  end

  defp raise_sequence_floor(_scope, _prefix, _year, _number), do: :ok

  # `PREFIX-YEAR-NNNN` as this counter writes it: the digits are zero-padded to
  # at least four, so a shorter run (`ORD-2026-7`) is not a number it hands out.
  defp configured_number_pattern(prefix, year, digits \\ "{4,15}"),
    do: "^#{Regex.escape(prefix)}-#{year}-([0-9]#{digits})$"

  defp lift_sequence(scope, prefix, year, floor) do
    lift = fn value ->
      from(s in NumberSequence,
        update: [
          set: [
            last_value: fragment("GREATEST(?, ?)", s.last_value, type(^value, :integer)),
            updated_at: fragment("now()")
          ]
        ]
      )
    end

    case repo().update_all(
           from(s in lift.(floor), where: s.scope == ^scope and s.year == ^year),
           []
         ) do
      {1, _} ->
        :ok

      {0, _} ->
        # No row yet: it starts at the rows already numbered, or the floor.
        value = max(sequence_seed(scope, prefix, year), floor)
        insert_sequence(scope, year, value, lift.(value))
        :ok
    end
  end

  defp insert_sequence(scope, year, value, on_conflict) do
    %NumberSequence{last_value: inserted} =
      repo().insert!(
        %NumberSequence{
          scope: scope,
          year: year,
          last_value: value,
          updated_at: UtilsDate.utc_now()
        },
        on_conflict: on_conflict,
        conflict_target: [:scope, :year],
        returning: [:last_value]
      )

    inserted
  end

  # What is already numbered, so an install that predates the counter carries
  # on from where it was: the rows of the year, whatever their numbers look like.
  #
  # An invoice counter that is not the first of its install has nothing of that
  # kind behind it, so it only looks at numbers of its own prefix, those typed
  # without the zeros (`INV-2026-7`) included. The other scopes read everything:
  # receipts because no unique index would catch a number issued twice, orders and
  # transactions because a gap in their numbers is not worth a second rule.
  defp sequence_seed(scope, prefix, year) do
    if own_numbers_only?(scope, year) do
      highest_number_of_year(scope, year, configured_number_pattern(prefix, year, "{1,15}"))
    else
      max(rows_of_year(scope, year), highest_number_of_year(scope, year))
    end
  end

  # A counter row of an earlier year, of any scope, says that numbers came from
  # counters before this year began.
  defp own_numbers_only?("invoice", year),
    do: repo().exists?(from(s in NumberSequence, where: s.year < ^year))

  defp own_numbers_only?(_scope, _year), do: false

  # Counted on the raw column with a half-open range of UTC instants - the year
  # `Date.utc_today().year` names (the former `DATE(column)` went by the
  # session's time zone). Only the orders' `inserted_at` is indexed, so that scan
  # can use the index (`DATE(column)` could not); the others stay sequential, once
  # per scope-year.
  defp rows_of_year("order", year) do
    {first, after_last} = year_bounds(year)

    Order
    |> where([o], o.inserted_at >= ^first and o.inserted_at < ^after_last)
    |> repo().aggregate(:count)
  end

  defp rows_of_year("invoice", year) do
    {first, after_last} = year_bounds(year)

    Invoice
    |> where([i], i.inserted_at >= ^first and i.inserted_at < ^after_last)
    |> repo().aggregate(:count)
  end

  defp rows_of_year("transaction", year) do
    {first, after_last} = year_bounds(year)

    Transaction
    |> where([t], t.inserted_at >= ^first and t.inserted_at < ^after_last)
    |> repo().aggregate(:count)
  end

  defp rows_of_year("receipt", year) do
    {first, after_last} = year_bounds(year)

    Invoice
    |> where([i], not is_nil(i.receipt_number))
    |> where([i], i.receipt_generated_at >= ^first and i.receipt_generated_at < ^after_last)
    |> repo().aggregate(:count)
  end

  # The first instant of the year and of the next one (UTC).
  defp year_bounds(year) do
    {DateTime.new!(Date.new!(year, 1, 1), ~T[00:00:00]),
     DateTime.new!(Date.new!(year + 1, 1, 1), ~T[00:00:00])}
  end

  # The highest NNNN among numbers shaped `PREFIX-YEAR-NNNN`, whatever the
  # prefix unless `pattern` names one. The digits are capped so a freak number
  # cannot overflow bigint.
  #
  # Orders, invoices and transactions only read rows from the last day of the
  # previous year on - a number of this year sits on a row made this year, give
  # or take a day for the clock - and a number a window misses is skipped on its
  # unique index. Receipts have no unique index, so nothing would catch a number
  # issued twice: their scan has no window and sees a number written long
  # before. It runs from `sequence_seed/3` - the first value of a scope-year, and
  # the no-row path of `lift_sequence/4` - never from the taken-number
  # look-ahead, which receipts do not go through.
  defp highest_number_of_year(scope, year, pattern \\ nil) do
    pattern = pattern || "-#{year}-([0-9]{1,15})$"
    since = DateTime.new!(Date.add(Date.new!(year, 1, 1), -1), ~T[00:00:00])

    highest =
      case scope do
        "order" ->
          repo().one(
            from(o in Order,
              where: o.inserted_at >= ^since,
              select: max(number_suffix(o.order_number, ^pattern))
            )
          )

        "invoice" ->
          repo().one(
            from(i in Invoice,
              where: i.inserted_at >= ^since,
              select: max(number_suffix(i.invoice_number, ^pattern))
            )
          )

        "receipt" ->
          repo().one(
            from(i in Invoice,
              where: not is_nil(i.receipt_number),
              select: max(number_suffix(i.receipt_number, ^pattern))
            )
          )

        "transaction" ->
          repo().one(
            from(t in Transaction,
              where: t.inserted_at >= ^since,
              select: max(number_suffix(t.transaction_number, ^pattern))
            )
          )
      end

    highest || 0
  end

  # ============================================
  # TRANSACTIONS
  # ============================================

  @doc """
  Lists all transactions with optional filters.

  ## Options

  - `:invoice_uuid` - Filter by invoice UUID
  - `:user_uuid` - Filter by user who created the transaction
  - `:payment_method` - Filter by payment method
  - `:type` - Filter by type: "payment" (amount > 0) or "refund" (amount < 0)
  - `:search` - Search by transaction number
  - `:limit` - Limit results
  - `:offset` - Offset for pagination
  - `:preload` - Associations to preload

  ## Examples

      Billing.list_transactions(invoice_uuid: "some-uuid")
      Billing.list_transactions(type: "payment", limit: 10)
  """
  def list_transactions(opts \\ []) do
    transactions =
      Transaction
      |> order_by([t], desc: t.inserted_at)
      |> filter_transactions(opts)
      |> repo().all()

    if preloads = opts[:preload] do
      repo().preload(transactions, preloads)
    else
      transactions
    end
  end

  defp filter_transactions(query, opts) do
    query
    |> filter_transactions_by_invoice(opts)
    |> filter_transactions_by_user(opts[:user_uuid])
    |> filter_transactions_by_payment_method(opts[:payment_method])
    |> filter_transactions_by_type(opts[:type])
    |> filter_transactions_by_search(opts[:search])
    |> maybe_limit(opts[:limit])
    |> maybe_offset(opts[:offset])
  end

  defp filter_transactions_by_invoice(query, opts) do
    if invoice_uuid = opts[:invoice_uuid] do
      where(query, [t], t.invoice_uuid == ^invoice_uuid)
    else
      query
    end
  end

  defp filter_transactions_by_user(query, nil), do: query

  defp filter_transactions_by_user(query, user_uuid) do
    where(query, [t], t.user_uuid == ^user_uuid)
  end

  defp filter_transactions_by_payment_method(query, nil), do: query

  defp filter_transactions_by_payment_method(query, payment_method) do
    where(query, [t], t.payment_method == ^payment_method)
  end

  defp filter_transactions_by_type(query, "payment"), do: where(query, [t], t.amount > 0)
  defp filter_transactions_by_type(query, "refund"), do: where(query, [t], t.amount < 0)
  defp filter_transactions_by_type(query, _), do: query

  defp filter_transactions_by_search(query, nil), do: query

  defp filter_transactions_by_search(query, search) do
    search_term = "%#{search}%"
    where(query, [t], ilike(t.transaction_number, ^search_term))
  end

  defp maybe_limit(query, nil), do: query
  defp maybe_limit(query, limit), do: limit(query, ^limit)

  defp maybe_offset(query, nil), do: query
  defp maybe_offset(query, offset), do: offset(query, ^offset)

  @doc """
  Lists transactions with count for pagination.
  """
  def list_transactions_with_count(opts \\ []) do
    transactions = list_transactions(opts)

    count_query =
      Transaction
      |> select([t], count(t.uuid))

    count_query =
      if invoice_uuid = opts[:invoice_uuid] do
        where(count_query, [t], t.invoice_uuid == ^invoice_uuid)
      else
        count_query
      end

    count_query =
      if payment_method = opts[:payment_method] do
        where(count_query, [t], t.payment_method == ^payment_method)
      else
        count_query
      end

    count_query =
      case opts[:type] do
        "payment" -> where(count_query, [t], t.amount > 0)
        "refund" -> where(count_query, [t], t.amount < 0)
        _ -> count_query
      end

    count_query =
      if search = opts[:search] do
        search_term = "%#{search}%"
        where(count_query, [t], ilike(t.transaction_number, ^search_term))
      else
        count_query
      end

    count = repo().one(count_query)

    {transactions, count}
  end

  @doc """
  Gets transactions for a specific invoice.
  """
  def list_invoice_transactions(invoice_uuid) when is_binary(invoice_uuid) do
    list_transactions(invoice_uuid: invoice_uuid, preload: [])
  end

  @doc """
  Gets a transaction by ID or UUID.
  """
  def get_transaction(id, opts \\ [])

  def get_transaction(id, opts) when is_binary(id) do
    transaction =
      if UUIDUtils.valid?(id) do
        repo().get_by(Transaction, uuid: id)
      else
        nil
      end

    if transaction && opts[:preload] do
      repo().preload(transaction, opts[:preload])
    else
      transaction
    end
  end

  def get_transaction(_, _opts), do: nil

  @doc """
  Gets a transaction by ID or UUID, raises if not found.
  """
  def get_transaction!(id, opts \\ []) do
    case get_transaction(id, opts) do
      nil -> raise Ecto.NoResultsError, queryable: Transaction
      transaction -> transaction
    end
  end

  @doc """
  Gets a transaction by number.
  """
  def get_transaction_by_number(number) do
    repo().get_by(Transaction, transaction_number: number)
  end

  @doc """
  Records a payment for an invoice.

  Creates a transaction with positive amount and updates invoice's paid_amount.
  If paid_amount >= total, marks invoice as paid and generates receipt.

  ## Parameters

  - `invoice` - The invoice to pay
  - `attrs` - Transaction attributes including :amount, :payment_method, :description
  - `admin_user` - The admin user recording the payment

  ## Examples

      {:ok, transaction} = Billing.record_payment(invoice, %{amount: "100.00", payment_method: "bank"}, admin)

  Takes the invoice row lock, then a transaction number, and a receipt number
  when the payment settles the invoice. #{@payment_note}
  """
  def record_payment(%Invoice{trashed_at: %DateTime{}}, _attrs, _admin_user),
    do: {:error, :invoice_trashed}

  def record_payment(%Invoice{} = invoice, attrs, admin_user) do
    amount = parse_decimal(attrs[:amount] || attrs["amount"])
    remaining = Invoice.remaining_amount(invoice)

    cond do
      # The UI already handles :not_payable; the context never returned it,
      # so a crafted event or a library caller could record money against a
      # draft or voided invoice - money in the ledger against a document
      # that was never issued.
      not Invoice.payable?(invoice) ->
        {:error, :not_payable}

      Decimal.compare(amount, Decimal.new(0)) != :gt ->
        {:error, :invalid_amount}

      # An invoice cannot take more than it is owed. The admin UI already
      # renders an :exceeds_remaining error the context never returned, so
      # a mistyped amount silently overstated cash: paid_amount ran past
      # total, remaining_amount/1 went negative, and the invoice flipped to
      # "paid" carrying more money than it billed.
      #
      # Overpayment IS a real business event, but it belongs in a credit or
      # a separate transaction an operator chooses deliberately - not as a
      # side effect of a typo.
      Decimal.compare(amount, remaining) == :gt ->
        {:error, :exceeds_remaining}

      true ->
        do_record_transaction(invoice, amount, attrs, admin_user)
    end
  end

  # The ledger row's shape, lifted out so do_record_transaction/4 stays
  # readable.
  # SELECT ... FOR UPDATE on the invoice row: serializes concurrent payment
  # recording for the SAME invoice so the balance check cannot be raced.
  defp lock_invoice_for_update(%Invoice{} = invoice) do
    fetch_locked_invoice(invoice) || invoice
  end

  # The same lock, but `nil` for a row that has vanished: for the callers that
  # would otherwise go on to UPDATE it and raise.
  defp fetch_locked_invoice(%Invoice{uuid: uuid}) do
    Invoice
    |> where([i], i.uuid == ^uuid)
    |> lock("FOR UPDATE")
    |> repo().one()
  end

  # Takes a transaction number and inserts the row, inside the caller's
  # transaction - see `insert_with_number/6`.
  defp insert_transaction(attrs) do
    build = fn number ->
      Transaction.changeset(%Transaction{}, Map.put(attrs, :transaction_number, number))
    end

    insert_with_number(
      build,
      "transaction",
      transaction_prefix(),
      :transaction_number,
      current_year()
    )
  end

  defp transaction_prefix, do: Settings.get_setting("billing_transaction_prefix", "TXN")

  defp build_transaction_attrs(invoice, amount, attrs, admin_user) do
    %{
      amount: amount,
      currency: invoice.currency,
      payment_method: attrs[:payment_method] || attrs["payment_method"] || "bank",
      description: attrs[:description] || attrs["description"],
      invoice_uuid: invoice.uuid,
      # A webhook- or worker-driven payment has NO admin actor, and
      # user_uuid is required - so every provider-confirmed payment failed
      # to insert: the customer was charged, the invoice stayed unpaid with
      # paid_amount 0, and there was no ledger row to reconcile against.
      # The invoice's own user is the right attribution for those.
      user_uuid: extract_user_uuid(admin_user) || invoice.user_uuid,
      # Carried, not dropped: callers already pass these, and
      # find_transaction_by_provider_id/1 needs them to match a later
      # refund webhook to the charge it reverses.
      provider_transaction_id:
        attrs[:provider_transaction_id] || attrs["provider_transaction_id"],
      provider_data: jsonable(attrs[:provider_data] || attrs["provider_data"] || %{})
    }
  end

  # `provider_data` is a `:map` column, and Ecto passes a struct through cast
  # AND dump untouched - the failure only surfaces at the JSON encoder, as a
  # raise from inside the repo transaction. That is the worst place for it:
  # the card has already been charged, the raise escapes the caller's `with`
  # (exceptions are not matched by `else`), and Oban retries the whole
  # renewal - charging the customer again.
  #
  # Providers hand us `%ChargeResult{}` / `%RefundResult{}` structs, so the
  # sanitizing belongs here at the library boundary rather than at each call
  # site: a host recording a payment from its own controller passes whatever
  # its provider client returned.
  defp jsonable(%Decimal{} = value), do: value
  defp jsonable(%Date{} = value), do: value
  defp jsonable(%Time{} = value), do: value
  defp jsonable(%DateTime{} = value), do: value
  defp jsonable(%NaiveDateTime{} = value), do: value

  defp jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()

  defp jsonable(%{} = map) do
    Map.new(map, fn {key, value} -> {jsonable_key(key), jsonable(value)} end)
  end

  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  defp jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()
  defp jsonable(value) when is_pid(value) or is_reference(value), do: inspect(value)
  defp jsonable(value), do: value

  defp jsonable_key(key) when is_atom(key) or is_binary(key), do: key
  defp jsonable_key(key), do: to_string(key)

  @doc """
  Records a refund for an invoice.

  Creates a transaction with negative amount and updates invoice's paid_amount.
  It moves no money: for a refund made some other way (a bank transfer). To
  return a provider payment through its provider, use `refund_at_provider/3`,
  which makes the refund there and records it.

  ## Parameters

  - `invoice` - The invoice to refund
  - `attrs` - Transaction attributes including :amount (positive value), :description (reason)
  - `admin_user` - The admin user recording the refund

  `attrs[:payment_method]` defaults to `"bank"`. A refund made at a payment
  provider (`Providers.create_refund/4`) must be recorded with that provider's
  method (`"stripe"`, ...) and its refund id as `:provider_transaction_id`;
  the provider's refund webhook reconciles against refunds of the payment's
  own method, so one recorded as `"bank"` is recorded again when the webhook
  arrives.

  ## Examples

      {:ok, transaction} = Billing.record_refund(invoice, %{amount: "50.00", description: "Partial refund"}, admin)

  Returns `{:ok, transaction}`, `{:error, :invalid_amount}` for an amount that
  is not positive, `{:error, :already_recorded}` when `:provider_transaction_id`
  names a refund the invoice already holds, or `{:error, :exceeds_paid_amount}`
  when the amount is more than the invoice has been paid. The bound is checked on the invoice struct
  first and again on the invoice row under lock, so a stale `invoice` cannot
  refund more than is currently paid.

  Takes the invoice row lock, then a transaction number. #{@payment_note}
  """
  def record_refund(%Invoice{trashed_at: %DateTime{}}, _attrs, _admin_user),
    do: {:error, :invoice_trashed}

  def record_refund(%Invoice{} = invoice, attrs, admin_user) do
    amount = parse_decimal(attrs[:amount] || attrs["amount"])
    max_refund = invoice.paid_amount

    cond do
      Decimal.compare(amount, Decimal.new(0)) != :gt ->
        {:error, :invalid_amount}

      Decimal.compare(amount, max_refund) == :gt ->
        {:error, :exceeds_paid_amount}

      true ->
        refund_id = attrs[:provider_transaction_id] || attrs["provider_transaction_id"]

        record_provider_refund(
          invoice,
          attrs,
          fn locked ->
            if refund_id_recorded?(locked, refund_id),
              do: {:error, :already_recorded},
              else: {:ok, amount}
          end,
          admin_user
        )
    end
  end

  # Internal webhook entry point. Read the refund ledger under the same
  # invoice lock as the insert, so concurrent deliveries cannot both claim
  # the same unrecorded part of a cumulative refund.
  @doc false
  def record_provider_refund(%Invoice{} = invoice, attrs, amount_fun, admin_user \\ nil)
      when is_function(amount_fun, 1) do
    do_record_transaction(
      invoice,
      fn locked ->
        case amount_fun.(locked) do
          {:ok, amount} ->
            if Decimal.positive?(amount),
              do: Decimal.negate(amount),
              else: repo().rollback(:invalid_amount)

          {:error, reason} ->
            repo().rollback(reason)
        end
      end,
      attrs,
      admin_user
    )
  end

  @doc false
  # Whether a refund row of `invoice` is booked under the provider's refund id.
  def refund_id_recorded?(%Invoice{uuid: uuid}, refund_id)
      when is_binary(refund_id) and refund_id != "" do
    repo().exists?(
      from(t in Transaction,
        where:
          t.invoice_uuid == ^uuid and t.amount < 0 and t.provider_transaction_id == ^refund_id
      )
    )
  end

  def refund_id_recorded?(_invoice, _refund_id), do: false

  @doc """
  Puts a refund that failed at the provider back on its invoice.

  A provider can accept a refund and fail it later (a closed card, a refund the
  bank returns): the customer never got the money, but the ledger had booked it.
  The webhook processor calls this for the refund's ledger row (`refund`, a
  negative transaction) with what the provider said (`failure`: `:provider`,
  `:refund_id`, `:status`, `:failure_reason`). Under the invoice lock it:

  - books a reversal: a positive row of the refunded amount, same method, with
    `provider_data` `"source" => "refund_failed"` and `"reverses_refund_uuid"`;
    `paid_amount` goes back up by it;
  - marks the refund row (`"refund_status"`, `"failure_reason"`,
    `"reversed_by_uuid"`), so later refunds do not count it as given back;
  - undoes a void a refund caused (`metadata["voided_by_refund"]`) once money is
    back on the invoice: `paid` when the ledger covers the total again, else
    `sent`/`overdue`. A void made by `void_invoice/3` stays;
  - adds an entry to `metadata["refund_failures"]`, which the admin invoice page
    shows.

  A linked order marked refunded stays refunded: the page says so, for the
  operator to settle. Returns `{:ok, reversal}`, `{:ok, :already_reversed}` (the
  failure arrived again: nothing changes) or `{:error, reason}`.
  """
  def reverse_failed_refund(%Transaction{} = refund, failure) when is_map(failure) do
    result =
      repo().transaction(fn ->
        with %Invoice{} = locked <- fetch_locked_invoice(%Invoice{uuid: refund.invoice_uuid}),
             %Transaction{} = stored <- repo().get(Transaction, refund.uuid),
             true <- Decimal.negative?(stored.amount) || repo().rollback(:not_a_refund),
             false <- refund_reversed?(stored) do
          book_refund_reversal(locked, stored, failure)
        else
          true -> :already_reversed
          nil -> repo().rollback(:not_found)
        end
      end)

    case result do
      {:ok, :already_reversed} ->
        {:ok, :already_reversed}

      {:ok, {reversal, broadcasts}} ->
        Enum.each(broadcasts, fn {fun, arg} -> apply(Events, fun, [arg]) end)
        for {:broadcast_invoice_paid, paid} <- broadcasts, do: resume_paid_subscription(paid)
        {:ok, reversal}

      error ->
        error
    end
  end

  defp refund_reversed?(%Transaction{uuid: uuid, provider_data: data}) do
    is_binary((data || %{})["reversed_by_uuid"]) or
      repo().exists?(
        from(t in Transaction,
          where: t.amount > 0 and fragment("?->>'reverses_refund_uuid'", t.provider_data) == ^uuid
        )
      )
  end

  defp book_refund_reversal(locked, refund, failure) do
    amount = Decimal.abs(refund.amount)
    refund_id = failure[:refund_id] || refund.provider_transaction_id

    attrs = %{
      payment_method: refund.payment_method,
      description: "Refund #{refund_id || refund.transaction_number} failed: put back",
      provider_data: %{
        "source" => "refund_failed",
        "reverses_refund_uuid" => refund.uuid,
        "refund_id" => refund_id,
        "refund_status" => failure[:status],
        "failure_reason" => failure[:failure_reason]
      }
    }

    case insert_transaction(build_transaction_attrs(locked, amount, attrs, nil)) do
      {:ok, reversal} ->
        refund
        |> Ecto.Changeset.change(
          provider_transaction_id: refund_id,
          provider_data:
            Map.merge(refund.provider_data || %{}, %{
              "refund_status" => failure[:status],
              "failure_reason" => failure[:failure_reason],
              "reversed_by_uuid" => reversal.uuid
            })
        )
        |> repo().update!()

        invoice = restore_after_failed_refund(locked, refund, reversal, failure)
        update_receipt_status(invoice)

        broadcasts =
          [{:broadcast_transaction_created, reversal}] ++
            if invoice.status == "paid" and locked.status == "void",
              do: [{:broadcast_invoice_paid, invoice}],
              else: []

        {reversal, broadcasts}

      {:exhausted, changeset} ->
        repo().rollback(changeset)

      {:error, changeset} ->
        repo().rollback(changeset)
    end
  end

  # "paid" only when the ledger covers the total again (another refund of it may have
  # gone through); otherwise owed, and overdue past its due date.
  defp restored_status(from, invoice, paid_amount) do
    cond do
      from == "paid" and Decimal.compare(paid_amount, invoice.total) != :lt -> "paid"
      from == "overdue" -> "overdue"
      invoice.due_date && Date.compare(invoice.due_date, Date.utc_today()) == :lt -> "overdue"
      true -> "sent"
    end
  end

  defp restore_after_failed_refund(locked, refund, reversal, failure) do
    metadata = locked.metadata || %{}

    entry = %{
      "refund_transaction_uuid" => refund.uuid,
      "reversal_transaction_uuid" => reversal.uuid,
      "refund_id" => failure[:refund_id] || refund.provider_transaction_id,
      "provider" => to_string(failure[:provider] || refund.payment_method),
      "amount" => Decimal.to_string(Decimal.abs(refund.amount)),
      "failure_reason" => failure[:failure_reason],
      "at" => now_iso()
    }

    metadata =
      Map.put(metadata, "refund_failures", (metadata["refund_failures"] || []) ++ [entry])

    paid_amount = calculate_invoice_paid_amount(locked.uuid)
    changes = %{paid_amount: paid_amount, metadata: metadata}

    # A void a refund caused (paid_amount reached zero) is undone once money is back
    # on the invoice - whichever of its refunds failed. A void made by
    # `void_invoice/3` has no such marker and stays. status_changeset/2 allows no
    # way out of "void", so the row is put back by hand, at the status its ledger
    # now supports.
    changes =
      case metadata["voided_by_refund"] do
        %{"from" => from} ->
          if locked.status == "void" and Decimal.positive?(paid_amount) do
            status = restored_status(from, locked, paid_amount)

            Map.merge(changes, %{
              status: status,
              voided_at: nil,
              paid_at: if(status == "paid", do: locked.paid_at),
              metadata: Map.delete(metadata, "voided_by_refund")
            })
          else
            changes
          end

        _ ->
          changes
      end

    restored = locked |> Ecto.Changeset.change(changes) |> repo().update!()

    # Handlers that undid their work on `:refunded` hear that it is paid again.
    if restored.status == "paid" and locked.status == "void" do
      InvoiceEvents.enqueue(:paid, restored)
    end

    restored
  end

  @doc """
  Refunds an invoice's provider payments AT THE PROVIDER and records the refunds.

  `record_refund/3` only books a refund in the ledger; this one returns the money:
  it calls the provider that took each payment (`Providers.create_refund/4`, with
  an idempotency key), then books the refund under its own id, with the payment it
  reversed named in `provider_data`. The provider's refund webhook that follows
  adds nothing (and books the refund itself if this call crashed in between).

  ## Attributes

  - `:amount` - what to refund; omitted or nil refunds everything refundable (a
    full refund). An amount is taken from the newest payments first.
  - `:description` - the ledger row's description (default "Refund via <provider>")
  - `:reason` - passed to the provider (Stripe: `"duplicate"`, `"fraudulent"`,
    `"requested_by_customer"`)
  - `:provider` - refund only payments of this provider
  - `:transaction_uuid` - refund only this payment
  - `:idempotency_key` - your own key for the provider calls (one per payment is
    derived from it). It is kept on the ledger row: asked again under it, nothing is
    sent. Without one a key is derived from what the ledger holds and the amount;
    Stripe keeps a refusal under such a key for 24 hours, so a refund it refused is
    refused again until then
  - `:confirmed_another` - the `seen` of `{:refund_already_recorded, held}`: an equal
    refund is on the invoice, and this is one more
  - `:confirmed_repeat` - the ids of `{:refund_repeat_unconfirmed, seen}`: send the
    unresolved refund again, or the one under a key that was called not made,
    although another refund was recorded since

  `admin_user` (a user, a scope or nil) is who the ledger rows are attributed to.
  Results and errors: `PhoenixKitBilling.ProviderRefunds`. A full refund voids
  the invoice and refunds its order as `record_refund/3` always has; the durable
  `:refunded` invoice event is enqueued with each row.

  ## Examples

      {:ok, [%{refund: refund, transaction: tx}]} =
        Billing.refund_at_provider(invoice, %{amount: "10.00", description: "Late cancel"}, admin)

      {:ok, _results} = Billing.refund_at_provider(invoice, %{}, nil)
  """
  def refund_at_provider(%Invoice{} = invoice, attrs \\ %{}, admin_user \\ nil),
    do: ProviderRefunds.refund(invoice, attrs, admin_user)

  @doc """
  What an admin does after checking at the provider that the unresolved refund
  (`Invoice.refund_pending/1`) was not made: clears it, so that the invoice can be
  refunded again. `key` is that mark's `"key"`, the one checked. When the refund
  WAS made, record it on the invoice instead.

  `{:ok, invoice, cleared}`, `cleared` being the mark removed (nil when there was
  none any more), or `{:error, :refund_unresolved}`: another refund is waiting
  now, the request may still be running, or the provider did make it (its state is
  `"not_recorded"`: see `dismiss_unrecorded_refund/2`).
  """
  @spec confirm_no_refund_made(Invoice.t(), String.t()) ::
          {:ok, Invoice.t(), map() | nil} | {:error, term()}
  def confirm_no_refund_made(%Invoice{} = invoice, key),
    do: ProviderRefunds.confirm_not_made(invoice, key)

  @doc """
  Clears the mark of a refund the provider made and the ledger would not take
  (state `"not_recorded"`), once an admin has recorded it by hand or settled that
  it needs no record. Returns what `confirm_no_refund_made/2` does.
  """
  @spec dismiss_unrecorded_refund(Invoice.t(), String.t()) ::
          {:ok, Invoice.t(), map() | nil} | {:error, term()}
  def dismiss_unrecorded_refund(%Invoice{} = invoice, key),
    do: ProviderRefunds.dismiss_unrecorded(invoice, key)

  @doc """
  What `refund_at_provider/3` could refund on `invoice` right now, through
  `provider` or any provider (nil): its provider payments less the refunds
  recorded against them, capped by `paid_amount`.
  """
  def provider_refundable_amount(%Invoice{} = invoice, provider \\ nil),
    do: ProviderRefunds.refundable_amount(invoice, provider)

  defp do_record_transaction(invoice, amount_or_fun, attrs, admin_user) do
    result =
      repo().transaction(fn ->
        LockWait.limit(repo())

        # Re-check the balance on the LOCKED invoice. The caller's check runs
        # on an invoice read before the transaction, so two concurrent
        # payments could each see the same remaining balance and both pass -
        # check-then-act on money. A positive amount that no longer fits
        # rolls the whole thing back. A refund (negative amount) is bounded
        # the same way by the locked invoice's paid_amount; without this the
        # second of two refunds that each fit only died later, when the
        # recalculated paid_amount went negative and `update!` raised.
        locked = lock_invoice_for_update(invoice)
        amount = transaction_amount(amount_or_fun, locked)
        transaction_attrs = build_transaction_attrs(locked, amount, attrs, admin_user)

        with {:error, reason} <- check_transaction_fits(locked, amount) do
          repo().rollback(reason)
        end

        insert_ledger_row(locked, amount, transaction_attrs)
      end)

    # PubSub only AFTER the commit: broadcasting inside the transaction let
    # a listener read the invoice before the change was visible. The
    # durable events were enqueued inside it (InvoiceEvents).
    case result do
      {:ok, {:exhausted, changeset}} ->
        {:error, changeset}

      {:ok, {transaction, broadcasts}} ->
        Enum.each(broadcasts, fn {fun, arg} -> apply(Events, fun, [arg]) end)

        for {:broadcast_invoice_paid, paid} <- broadcasts, do: resume_paid_subscription(paid)

        for {:broadcast_transaction_refunded, refund} <- broadcasts,
            do: close_checkout_of_refunded_void(refund.invoice_uuid)

        for {:broadcast_transaction_created, payment} <- broadcasts,
            do: CheckoutClosing.after_payment(payment.invoice_uuid, payment)

        {:ok, transaction}

      error ->
        error
    end
  end

  # A refund that takes the invoice to zero voids it (`handle_refund_transaction/1`)
  # without `void_invoice/3`: the sessions still open for the rest of a part-paid
  # invoice are closed here, after the commit, as a void would close them.
  defp close_checkout_of_refunded_void(invoice_uuid) do
    with %Invoice{status: "void"} = invoice <- repo().get(Invoice, invoice_uuid),
         do: CheckoutClosing.after_refund_void(invoice)

    :ok
  end

  defp transaction_amount(amount_fun, locked) when is_function(amount_fun, 1),
    do: amount_fun.(locked)

  defp transaction_amount(amount, _locked), do: amount

  # Inside the transaction, with the invoice locked: the ledger row, then the
  # invoice brought in line with it. Returns what the transaction returns.
  defp insert_ledger_row(locked, amount, transaction_attrs) do
    case insert_transaction(transaction_attrs) do
      {:ok, transaction} ->
        # From the LOCKED invoice: `paid_amount_changeset/2` is a plain
        # `change/2`, so against the caller's older struct it drops the
        # update whenever the ledger sum happens to equal the old value,
        # leaving the column out of step with the ledger.
        invoice_broadcasts = apply_transaction_to_invoice(locked, amount, transaction)
        if Decimal.positive?(amount), do: close_booked_charge(locked, transaction)
        # A refund now on the ledger may be the one whose outcome was unknown.
        if Decimal.negative?(amount),
          do: ProviderRefunds.settle_booked(fetch_locked_invoice(locked), transaction)

        transaction_broadcast =
          if Decimal.negative?(amount),
            do: {:broadcast_transaction_refunded, transaction},
            else: {:broadcast_transaction_created, transaction}

        {transaction, [transaction_broadcast | invoice_broadcasts]}

      # A run of taken numbers: the invoice is untouched, and the counter
      # keeps its progress past them.
      {:exhausted, changeset} ->
        {:exhausted, changeset}

      {:error, changeset} ->
        repo().rollback(changeset)
    end
  end

  # A charge held as `not_recorded` that is now on the ledger (the provider's webhook
  # booked it) leaves an admin nothing to refund or book.
  defp close_booked_charge(%Invoice{} = locked, %Transaction{} = transaction) do
    stored = fetch_locked_invoice(locked)
    entries = Invoice.unbooked_payments(stored)
    closed = Enum.map(entries, &close_if_booked(&1, transaction))

    if closed != entries do
      stored
      |> Ecto.Changeset.change(metadata: Map.put(stored.metadata, "unbooked_payments", closed))
      |> repo().update!()
    end
  end

  defp close_if_booked(%{"reason" => "not_recorded"} = entry, transaction) do
    if not is_binary(entry["resolved_at"]) and booked_charge?(entry, transaction) do
      Map.merge(entry, %{"resolved_at" => now_iso(), "resolution" => "booked"})
    else
      entry
    end
  end

  defp close_if_booked(entry, _transaction), do: entry

  # The same charge: provider, currency, amount, and one of its ids.
  defp booked_charge?(%{"amount" => amount} = entry, transaction) when is_binary(amount) do
    entry["provider"] == transaction.payment_method and
      entry["currency"] == transaction.currency and
      Decimal.equal?(Decimal.new(amount), transaction.amount) and
      shares_id?(entry, transaction)
  end

  defp booked_charge?(_entry, _transaction), do: false

  defp shares_id?(entry, %Transaction{} = transaction) do
    data = transaction.provider_data || %{}

    booked = [
      transaction.provider_transaction_id
      | Enum.map([:charge_id, :payment_intent_id, :id], &(data[&1] || data[to_string(&1)]))
    ]

    Enum.any?(
      [entry["charge_id"], entry["payment_intent_id"]],
      &(is_binary(&1) and &1 != "" and &1 in booked)
    )
  end

  # What the LOCKED invoice allows: see the comments in do_record_transaction/4.
  defp check_transaction_fits(locked, amount) do
    cond do
      # Trashed since the caller read the invoice: nothing is booked on it.
      Invoice.trashed?(locked) ->
        {:error, :invoice_trashed}

      Decimal.positive?(amount) and
          Decimal.compare(amount, Invoice.remaining_amount(locked)) == :gt ->
        {:error, :exceeds_remaining}

      # `record_payment/3` checked this on the caller's struct. A void
      # committed since would let money land on a void invoice. After the
      # balance check so that the second of two payments that each cover the
      # balance still reads `:exceeds_remaining`, not `:not_payable` (the
      # first one made the invoice "paid"). Refunds (negative amounts) are
      # bounded by what was paid instead.
      Decimal.positive?(amount) and not Invoice.payable?(locked) ->
        {:error, :not_payable}

      Decimal.negative?(amount) and
          Decimal.compare(Decimal.negate(amount), locked.paid_amount) == :gt ->
        {:error, :exceeds_paid_amount}

      true ->
        :ok
    end
  end

  # Inside the transaction: brings the invoice in line with its ledger and
  # returns the broadcasts to send once it commits.
  defp apply_transaction_to_invoice(invoice, amount, transaction) do
    new_paid_amount = calculate_invoice_paid_amount(invoice.uuid)

    invoice
    |> Invoice.paid_amount_changeset(new_paid_amount)
    |> repo().update!()

    updated_invoice = get_invoice!(invoice.uuid)

    became_paid =
      if Invoice.fully_paid?(updated_invoice) && updated_invoice.status in ["sent", "overdue"] do
        config = get_config()
        receipt_number = next_number("receipt", config.receipt_prefix, current_year())

        paid =
          updated_invoice
          |> Invoice.paid_changeset(receipt_number)
          |> repo().update!()

        order_broadcasts = maybe_mark_linked_order_paid(paid)
        InvoiceEvents.enqueue(:paid, paid)
        # A provider-confirmed payment arrives HERE (webhooks call
        # record_payment/3), and never used to announce the invoice as paid
        # at all — only the admin "Mark paid" action did.
        [{:broadcast_invoice_paid, paid} | order_broadcasts]
      else
        []
      end

    if Decimal.negative?(amount) do
      order_broadcasts = handle_refund_transaction(invoice.uuid, transaction.uuid)
      InvoiceEvents.enqueue(:refunded, get_invoice!(invoice.uuid))
      became_paid ++ order_broadcasts
    else
      became_paid
    end
  end

  @doc """
  Calculates the total paid amount for an invoice from all transactions.
  """
  def calculate_invoice_paid_amount(invoice_uuid) when is_binary(invoice_uuid) do
    Transaction
    |> where([t], t.invoice_uuid == ^invoice_uuid)
    |> select([t], sum(t.amount))
    |> repo().one()
    |> case do
      nil -> Decimal.new(0)
      amount -> amount
    end
  end

  def calculate_invoice_paid_amount(_), do: Decimal.new(0)

  @doc """
  Updates an invoice's paid_amount based on its transactions.
  """
  def update_invoice_paid_amount(%Invoice{} = invoice) do
    new_paid_amount = calculate_invoice_paid_amount(invoice.uuid)

    invoice
    |> Invoice.paid_amount_changeset(new_paid_amount)
    |> repo().update()
  end

  @doc """
  Gets the remaining amount for an invoice.
  """
  def get_invoice_remaining_amount(%Invoice{} = invoice) do
    Invoice.remaining_amount(invoice)
  end

  @doc """
  Takes the next transaction number (`TXN-2026-0001`) from the counter.

  Call it inside the transaction that inserts the transaction row: the counter
  row stays locked until that transaction ends, and a rollback gives the number
  back. Called on its own it uses up a value.
  """
  def generate_transaction_number do
    next_number("transaction", transaction_prefix(), current_year())
  end

  defp parse_decimal(value) when is_binary(value) do
    case Number.parse_decimal(value) do
      {:ok, decimal} -> decimal
      {:error, _reason} -> Decimal.new(0)
    end
  end

  defp parse_decimal(%Decimal{} = value), do: value
  defp parse_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp parse_decimal(value) when is_float(value), do: Decimal.from_float(value)
  defp parse_decimal(_), do: Decimal.new(0)

  # ============================================
  # SUBSCRIPTIONS
  # ============================================

  alias PhoenixKitBilling.{PaymentMethod, Subscription, SubscriptionType}

  @doc """
  Counts every subscription by status, whatever a list page filters by.

  Returns a map of status to count; a status no subscription has is absent.
  """
  @spec count_subscriptions_by_status() :: %{String.t() => non_neg_integer()}
  def count_subscriptions_by_status do
    from(s in Subscription, group_by: s.status, select: {s.status, count(s.uuid)})
    |> repo().all()
    |> Map.new()
  end

  @doc """
  Lists all subscriptions for a user.

  ## Options

  - `:status` - Filter by status (e.g., "active", "cancelled")
  - `:preload` - Associations to preload (default: [:subscription_type])

  ## Examples

      Billing.list_subscriptions(user_uuid)
      Billing.list_subscriptions(user_uuid, status: "active")
  """
  def list_subscriptions(opts \\ [])

  def list_subscriptions(opts) when is_list(opts) do
    status = Keyword.get(opts, :status)
    search = Keyword.get(opts, :search)
    preloads = Keyword.get(opts, :preload, [:subscription_type])

    query =
      from(s in Subscription,
        order_by: [desc: s.inserted_at]
      )

    query =
      if status do
        from(s in query, where: s.status == ^status)
      else
        query
      end

    query =
      if search && search != "" do
        search_term = "%#{search}%"
        from(s in query, join: u in assoc(s, :user), where: ilike(u.email, ^search_term))
      else
        query
      end

    query
    |> repo().all()
    |> repo().preload(preloads)
  end

  @doc """
  Lists all subscriptions for a specific user.

  ## Options
    * `:status` - filter by status (e.g., "active", "cancelled")
    * `:preload` - list of associations to preload (default: [:subscription_type])

  ## Examples

      Billing.list_user_subscriptions(user.uuid)
      Billing.list_user_subscriptions(user.uuid, status: "active")
  """
  def list_user_subscriptions(user_uuid, opts \\ []) do
    status = Keyword.get(opts, :status)
    preloads = Keyword.get(opts, :preload, [:subscription_type])

    query =
      from(s in Subscription,
        where: s.user_uuid == ^user_uuid,
        order_by: [desc: s.inserted_at]
      )

    query =
      if status do
        from(s in query, where: s.status == ^status)
      else
        query
      end

    query
    |> repo().all()
    |> repo().preload(preloads)
  end

  @doc """
  The features a user has by subscription now: those of the plan of every subscription
  of theirs that is in service (`PhoenixKitBilling.Subscription.in_service?/2`), each
  named once.

  A plan's features are the strings of its `features` list, read from the plan as it is
  now. A plan no longer offered to new subscribers still counts for those who have it.
  An unknown user, or something that is not a user's uuid, has none. Like the other
  functions here, it does not ask whether billing is enabled.

  ## Examples

      Billing.user_features(user.uuid)
      #=> ["api_access", "priority_support"]
  """
  @spec user_features(String.t() | nil) :: [String.t()]
  def user_features(user_uuid) do
    if UUIDUtils.valid?(user_uuid) do
      from(s in Subscription,
        join: t in assoc(s, :subscription_type),
        where: s.user_uuid == ^user_uuid and s.status != "cancelled",
        order_by: [asc: s.inserted_at, asc: s.uuid],
        select: {s, t.features}
      )
      |> repo().all()
      |> Enum.filter(fn {subscription, _features} -> Subscription.in_service?(subscription) end)
      |> Enum.flat_map(fn {_subscription, features} -> features end)
      |> Enum.uniq()
    else
      []
    end
  end

  @doc """
  Whether a user has `feature` by a subscription now: see `user_features/1`.

  The name is compared as the plan has it, capital letters included. One query.

  ## Examples

      if Billing.user_has_feature?(user.uuid, "api_access"), do: ...
  """
  @spec user_has_feature?(String.t() | nil, String.t()) :: boolean()
  def user_has_feature?(user_uuid, feature) when is_binary(feature),
    do: feature in user_features(user_uuid)

  @doc """
  Gets a subscription by ID or UUID.

  ## Options
    * `:preload` - list of associations to preload (default: [])
  """
  def get_subscription(id, opts \\ [])

  def get_subscription(id, opts) when is_binary(id) do
    preloads = Keyword.get(opts, :preload, [])

    subscription =
      if UUIDUtils.valid?(id) do
        repo().get_by(Subscription, uuid: id)
      else
        nil
      end

    if subscription, do: repo().preload(subscription, preloads), else: nil
  end

  def get_subscription(_, _opts), do: nil

  @doc """
  Gets a subscription by ID or UUID, raises if not found.
  """
  def get_subscription!(id) do
    case get_subscription(id) do
      nil -> raise Ecto.NoResultsError, queryable: Subscription
      subscription -> subscription
    end
  end

  @doc """
  Creates a new subscription for a user.

  A subscription pays in advance. A plan with no trial is charged here, for the period
  that starts today, and the card has to be there: `:payment_method_uuid` is required.
  A trial takes no card and no money: its period ends with the trial, and the renewal
  worker charges it then. A free plan has nothing to charge.

  The subscription stores the plan's price, name and currency, and pays those until
  `change_subscription_type/3` or `apply_plan_price/1` moves it. The price has the tax
  inside it (see `PhoenixKitBilling.Workers.SubscriptionCharge`).

  ## Parameters

  - `user_uuid` - The user creating the subscription (UUID)
  - `attrs` - Subscription attributes:
    - `:subscription_type_uuid` - Required: subscription type UUID
    - `:billing_profile_uuid` - Optional: billing profile UUID to use
    - `:payment_method_uuid` - The saved payment method to charge
    - `:trial_days` - Optional: override type's trial days. Over 365, and over
      what the type itself gives, is a changeset error
    - `:plan_uuid` - Alternative: can use `:plan_uuid` instead of `:subscription_type_uuid`

  ## Returns

  `{:ok, subscription}`, or `{:error, reason}`:

  - `:no_payment_method` - nothing to charge, and nothing was created;
  - `:in_transaction` - it would charge the card inside the caller's transaction, whose
    rollback would lose the record of the payment. Nothing was created;
  - a declined charge's reason - the subscription did not start: it is left cancelled
    and its invoice void, as the record of the attempt;
  - `{:charged_not_recorded, reason}` - the money was taken and the ledger refused it.
    The subscription is left past due, not retried, for an operator.
  - `{:first_charge_retrying, reason}` - the charge failed without a refusal (a timeout,
    a provider error). The subscription exists, past due with its invoice open, and
    dunning retries it.

  ## Examples

      Billing.create_subscription(user.uuid, %{
        subscription_type_uuid: type.uuid,
        payment_method_uuid: method.uuid
      })

      Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid, trial_days: 14})

      # Using plan_uuid parameter
      Billing.create_subscription(user.uuid, %{plan_uuid: type.uuid, trial_days: 14})
  """
  def create_subscription(user_uuid, attrs) do
    type_uuid =
      attrs[:subscription_type_uuid] || attrs["subscription_type_uuid"] ||
        attrs[:plan_uuid] || attrs["plan_uuid"]

    # Asked before the transaction below opens: a first charge cannot run in one.
    in_transaction? = repo().in_transaction?()

    with :ok <- ensure_payment_method_usable(user_uuid, attrs),
         :ok <- ensure_trial_length(type_uuid, attrs),
         {:ok, {subscription, charge_now?}} <-
           insert_on_type(user_uuid, type_uuid, attrs, in_transaction?),
         {:ok, started} <- take_first_charge(subscription, charge_now?) do
      Events.broadcast_subscription_created(started)
      {:ok, started}
    end
  end

  # Asked before the transaction: working out a date that many days ahead can take
  # minutes, and the type's row is held meanwhile. A type stored with a longer trial
  # than the bound still gives it.
  defp ensure_trial_length(type_uuid, attrs) do
    days = attrs[:trial_days]
    max = SubscriptionType.max_trial_days()

    if is_integer(days) and days > max and days > stored_trial_days(type_uuid) do
      changeset =
        %Subscription{}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:trial_days, "must be less than or equal to %{number}",
          validation: :number,
          kind: :less_than_or_equal_to,
          number: max
        )

      {:error, %{changeset | action: :insert}}
    else
      :ok
    end
  end

  defp stored_trial_days(type_uuid) do
    case get_subscription_type(type_uuid) do
      {:ok, %{trial_days: days}} when is_integer(days) -> days
      _ -> 0
    end
  end

  # The type is held for share while the subscription is written, so an edit of its
  # billing interval either sees this subscriber or is seen by the sign-up.
  defp insert_on_type(user_uuid, type_uuid, attrs, in_transaction?) do
    unwrap_transaction(fn ->
      with {:ok, type} <- lock_subscription_type(type_uuid, "FOR SHARE"),
           trial_days = attrs[:trial_days] || type.trial_days || 0,
           charge_now? = trial_days <= 0 and Decimal.positive?(type.price),
           :ok <- ensure_first_charge_possible(charge_now?, attrs, in_transaction?),
           {:ok, subscription} <-
             insert_subscription(user_uuid, type, attrs, trial_days, charge_now?) do
        {:ok, {subscription, charge_now?}}
      end
    end)
  end

  defp lock_subscription_type(uuid, mode) do
    query =
      if UUIDUtils.valid?(uuid) do
        SubscriptionType |> where([t], t.uuid == ^uuid)
      end

    case query && repo().one(lock_row(query, mode)) do
      nil -> {:error, :subscription_type_not_found}
      type -> {:ok, type}
    end
  end

  defp lock_row(query, "FOR SHARE"), do: lock(query, "FOR SHARE")
  defp lock_row(query, "FOR UPDATE"), do: lock(query, "FOR UPDATE")

  defp ensure_first_charge_possible(false, _attrs, _in_transaction?), do: :ok

  defp ensure_first_charge_possible(true, attrs, in_transaction?) do
    cond do
      in_transaction? ->
        {:error, :in_transaction}

      (attrs[:payment_method_uuid] || attrs["payment_method_uuid"]) in [nil, ""] ->
        {:error, :no_payment_method}

      true ->
        :ok
    end
  end

  defp insert_subscription(user_uuid, type, attrs, trial_days, charge_now?) do
    now = UtilsDate.utc_now()
    trial_end = if trial_days > 0, do: DateTime.add(now, trial_days, :day)

    subscription_attrs =
      type
      |> plan_snapshot()
      |> Map.merge(%{
        user_uuid: user_uuid,
        subscription_type_uuid: type.uuid,
        billing_profile_uuid: attrs[:billing_profile_uuid],
        payment_method_uuid: attrs[:payment_method_uuid] || attrs["payment_method_uuid"],
        status: if(trial_end, do: "trialing", else: "active"),
        current_period_start: now,
        current_period_end: first_period_end(type, trial_end, now, charge_now?),
        trial_start: if(trial_end, do: now),
        trial_end: trial_end
      })

    %Subscription{}
    |> Subscription.changeset(subscription_attrs)
    # A savepoint: a refused write leaves the caller's transaction usable, so the
    # changeset comes back as a value.
    |> repo().insert(mode: :savepoint)
  end

  # A trial's period is the trial. A first charge starts from a period of no length,
  # which the payment ends: if the charge never finishes, it is due and the daily
  # renewal run takes it from there.
  defp first_period_end(_type, %DateTime{} = trial_end, _now, _charge_now?), do: trial_end
  defp first_period_end(_type, nil, now, true), do: now

  defp first_period_end(type, nil, _now, false) do
    type |> SubscriptionType.next_billing_date(Date.utc_today()) |> datetime_from_date()
  end

  defp take_first_charge(subscription, false), do: {:ok, subscription}
  defp take_first_charge(subscription, true), do: SubscriptionCharge.first_charge(subscription)

  # What a subscription keeps of its plan: the plan can change, what was sold cannot.
  defp plan_snapshot(%SubscriptionType{} = type) do
    %{
      plan_name: type.name,
      price: type.price,
      # §3.3: base = is_default row (billing_default_currency is no longer read)
      currency: type.currency || base_currency_code()
    }
  end

  @doc """
  Cancels a subscription.

  ## Options

  - `immediately: true` - Cancel immediately instead of at period end
  - `if_unchanged: true` - Cancel only what the given struct shows: decided on the
    stored row, under its lock, and if its status, period end or pending cancellation
    has moved since (a renewal ran, someone else changed it), nothing is written and
    `{:error, :subscription_changed}` is returned. Without it the struct is written
    as given. For a person cancelling what a page showed them.

  ## Examples

      Billing.cancel_subscription(subscription)
      Billing.cancel_subscription(subscription, immediately: true)
  """
  def cancel_subscription(%Subscription{} = subscription, opts \\ []) do
    immediately = Keyword.get(opts, :immediately, false)

    cancel = &Subscription.cancel_changeset(&1, immediately)

    result =
      if Keyword.get(opts, :if_unchanged, false),
        do: write_if_unchanged(subscription, cancel),
        else: write_as_given(subscription, cancel)

    case result do
      {:ok, cancelled_subscription} ->
        Events.broadcast_subscription_cancelled(cancelled_subscription)
        {:ok, cancelled_subscription}

      error ->
        error
    end
  end

  # The struct may be stale, so what the status was is read from the row.
  defp write_as_given(%Subscription{} = shown, build) do
    stored = repo().get(Subscription, shown.uuid)

    with {:ok, updated} <- shown |> build.() |> repo().update(),
         do: announce_change({:ok, {stored, updated}})
  end

  # After the commit. `Events` sends nothing while the caller's transaction is open.
  defp announce_change({:ok, {stored, updated}}) do
    Events.broadcast_subscription_change(stored, updated)
    {:ok, updated}
  end

  defp announce_change(refused), do: refused

  @doc """
  Moves the end of the current period `days` later, as the given struct shows it.

  Decided on the stored row, under its lock: if its status, period end or pending
  cancellation has moved since the struct was read (a renewal ran, someone else
  extended or cancelled it), nothing is written and `{:error, :subscription_changed}`
  is returned. The end only ever moves later.

  Refused with `{:error, :subscription_period_billed}` while the subscription is past
  due, or its current period has an invoice, paid or not. The retry, the daily run and
  the invoice all go by the end it has: moved, the period would never be collected, or
  would be billed a second time. Mark the invoice paid and the period moves on.

  Returns `{:ok, subscription}`, `{:error, :subscription_changed}`,
  `{:error, :subscription_period_billed}` or `{:error, :not_found}`.
  """
  def extend_subscription(
        %Subscription{current_period_end: %DateTime{}} = subscription,
        days
      )
      when is_integer(days) and days > 0 do
    write_if_unchanged(subscription, fn stored ->
      if period_open?(stored) do
        period_end = DateTime.add(stored.current_period_end, days, :day)
        Ecto.Changeset.change(stored, current_period_end: period_end)
      else
        {:error, :subscription_period_billed}
      end
    end)
  end

  # Nothing has been billed for the current period, and no retry is waiting on it.
  defp period_open?(%Subscription{status: "past_due"}), do: false

  defp period_open?(%Subscription{} = stored),
    do: is_nil(SubscriptionCharge.current_period_invoice(stored))

  # Writes over the row only while it is what the caller's struct shows. The lock also
  # waits out a renewal that is charging this subscription.
  defp write_if_unchanged(%Subscription{} = shown, build) do
    unchanged? = fn stored ->
      stored.status == shown.status and stored.current_period_end == shown.current_period_end and
        stored.cancel_at_period_end == shown.cancel_at_period_end
    end

    transition_subscription(shown, unchanged?, :subscription_changed, build)
  end

  @doc """
  Pauses a subscription.

  Paused subscriptions don't renew until resumed. Only an active or trialing
  subscription can be paused: a past due one is left to dunning.

  Decides on the stored row, under its lock. Returns `{:ok, subscription}`,
  `{:error, :subscription_not_pausable}` or `{:error, :not_found}`.
  """
  def pause_subscription(%Subscription{} = subscription) do
    transition_subscription(
      subscription,
      &Subscription.pausable?/1,
      :subscription_not_pausable,
      &Subscription.pause_changeset/1
    )
  end

  @doc """
  Resumes a paused subscription, or takes back a pending cancellation. A trial stays a
  trial. A cancelled subscription does not come back.

  A subscription paused past the end of its period starts a new one when it is
  resumed: its period becomes one of no length, starting and ending now (the shape a
  new subscription's first charge has), so the next daily run charges one full
  interval and the next end is the resume date plus one interval. The days that were
  paid and not used before the pause are not credited. That is only done when the
  old period has no invoice: one that was paid (by hand, while paused) pays the
  period up to the next billing date, as before, and one still open is refused with
  `{:error, :period_invoice_open}` (void it, or record its payment, first), so the
  same interval is never charged twice. A pause that ends before the period does
  keeps the period.

  Decides on the stored row, under its lock. Returns `{:ok, subscription}`,
  `{:error, :subscription_not_resumable}`, `{:error, :period_invoice_open}` or
  `{:error, :not_found}`.
  """
  def resume_subscription(%Subscription{} = subscription) do
    transition_subscription(
      subscription,
      &Subscription.resumable?/1,
      :subscription_not_resumable,
      &resume_changes/1
    )
  end

  @doc """
  Whether resuming this paused subscription starts a new period today (its period
  ended while it was paused): the customer is then charged one full period at the
  next daily run. For the Resume confirmation; `resume_subscription/1` decides on
  the stored row.
  """
  @spec resume_starts_new_period?(Subscription.t()) :: boolean()
  def resume_starts_new_period?(%Subscription{
        status: "paused",
        current_period_end: %DateTime{} = ends
      }),
      do: DateTime.compare(ends, UtilsDate.utc_now()) == :lt

  def resume_starts_new_period?(%Subscription{}), do: false

  defp resume_changes(%Subscription{} = stored) do
    if resume_starts_new_period?(stored) do
      case SubscriptionCharge.current_period_invoice(stored) do
        nil ->
          now = DateTime.truncate(UtilsDate.utc_now(), :second)

          stored
          |> Subscription.resume_changeset()
          |> Ecto.Changeset.change(current_period_start: now, current_period_end: now)

        %Invoice{status: "paid"} ->
          Subscription.resume_changeset(stored)

        %Invoice{} ->
          {:error, :period_invoice_open}
      end
    else
      Subscription.resume_changeset(stored)
    end
  end

  # The struct may be from before a cancellation. The lock also waits out a renewal
  # that is charging this subscription.
  defp transition_subscription(%Subscription{uuid: uuid} = subscription, allowed?, refusal, build) do
    unwrap_transaction(fn ->
      LockWait.limit(repo())

      stored = Subscription |> where([s], s.uuid == ^uuid) |> lock("FOR UPDATE") |> repo().one()

      cond do
        is_nil(stored) ->
          {:error, :not_found}

        allowed?.(stored) ->
          write_transition(stored, subscription, build)

        true ->
          {:error, refusal}
      end
    end)
    |> announce_change()
  end

  # `build` returns a changeset, or an error that is returned as it is.
  defp write_transition(%Subscription{} = stored, %Subscription{} = shown, build) do
    change =
      Subscription.__schema__(:associations)
      |> Enum.reduce(stored, &carry_association(&1, &2, shown))
      |> build.()

    with %Ecto.Changeset{} <- change,
         {:ok, updated} <- repo().update(change),
         do: {:ok, {stored, updated}}
  end

  # Fields the generic `update_subscription/2` is allowed to touch.
  # Lifecycle/status fields (`status`, `cancel_at_period_end`,
  # `cancelled_at`, `grace_period_end`, renewal bookkeeping) are
  # deliberately excluded: status transitions must go through the
  # dedicated `cancel_subscription/1`, `pause_subscription/1`,
  # `resume_subscription/1`, and `activate_subscription/2` functions so
  # their broadcasts and side effects always run.
  @updatable_subscription_fields ~w(
    plan_name
    price
    currency
    provider
    provider_subscription_id
    current_period_start
    current_period_end
    trial_start
    trial_end
    last_renewal_error
    metadata
    billing_profile_uuid
    subscription_type_uuid
    payment_method_uuid
  )a

  @doc """
  Updates a subscription with the given attributes.

  Useful for administrative adjustments such as changing the payment method. To
  extend the billing period use `extend_subscription/2`, which does not write over
  a renewal. Status/lifecycle fields are *not*
  updatable here — use the dedicated `cancel_subscription/1`,
  `pause_subscription/1`, and `resume_subscription/1` functions instead,
  so their broadcasts and bookkeeping always fire.

  To move a subscription to another type, use `change_subscription_type/3`. This
  function writes `subscription_type_uuid`, `price` and `currency` as given: the
  type is not looked at, its row is not locked, and an open invoice that records no
  billing length does not hold the change back.
  """
  def update_subscription(%Subscription{} = subscription, attrs) do
    with :ok <- ensure_payment_method_usable(subscription.user_uuid, attrs) do
      changeset = Subscription.changeset(subscription, safe_subscription_attrs(attrs))

      LockWait.write(repo(), fn -> repo().update(changeset) end)
    end
  end

  # Rejects a payment_method_uuid that isn't one of the user's own active
  # methods. Enforced here in the context — not only in the SubscriptionForm
  # LiveView — so every caller of create_subscription/2 and
  # update_subscription/2 is covered (the changeset only FK-checks the UUID,
  # which proves existence, not ownership). A nil/absent/blank payment method
  # is allowed; the field is optional.
  defp ensure_payment_method_usable(user_uuid, attrs) do
    case attrs[:payment_method_uuid] || attrs["payment_method_uuid"] do
      blank when blank in [nil, ""] ->
        :ok

      pm_uuid ->
        pm_uuid = to_string(pm_uuid)

        user_uuid
        |> list_payment_methods(status: "active")
        |> Enum.any?(fn pm -> to_string(pm.uuid) == pm_uuid end)
        |> if(do: :ok, else: {:error, :payment_method_not_usable})
    end
  end

  defp safe_subscription_attrs(attrs) do
    allowed_strings = Enum.map(@updatable_subscription_fields, &Atom.to_string/1)

    Enum.filter(attrs, fn
      {key, _value} when is_atom(key) -> key in @updatable_subscription_fields
      {key, _value} when is_binary(key) -> key in allowed_strings
      _ -> false
    end)
    |> Map.new()
  end

  @doc """
  Changes a subscription's type.

  The subscription takes the new plan's price, name and currency, and pays them from
  its next period: an invoice already made for this one keeps its amount, and the
  period itself does not move.

  Decides on the stored row, under its lock, so a struct read before another change
  cannot leave a part of the old plan behind. A cancelled subscription and a plan
  that is not active are refused.

  The period is moved by the length its invoice was made for. An invoice of the
  current period that does not record one (made before lengths were stored) would be
  moved by the plan's, so while there is one, only a plan of the same billing
  interval is taken: any other is `{:error, :period_invoice_open}`. Void the
  invoice, or record its payment and wait for the next period, first.

  ## Options

  - `:only_if` - a further condition on the stored subscription, for a caller that
    offers the change in fewer states.
  - `:with_previous` - `true` returns `{:ok, subscription, previous}`, `previous`
    being the row as it was before the change, for an audit trail.
  - `:offered` - the type as the caller showed it. If its price, currency or billing
    interval has changed since, nothing is written.
  - `:payment_method_uuid` - the payment method to set in the same write, so that
    the two never change one without the other. `nil` clears it.

  Returns `{:ok, subscription}`, `{:error, :subscription_type_not_found}`,
  `{:error, :subscription_type_inactive}`, `{:error, :subscription_type_price_changed}`,
  `{:error, :subscription_not_changeable}`, `{:error, :payment_method_not_usable}`,
  `{:error, :period_invoice_open}`, `{:error, :not_found}` or `{:error, changeset}`.
  """
  def change_subscription_type(%Subscription{} = subscription, new_type_uuid, opts \\ []) do
    payment = opts |> Keyword.take([:payment_method_uuid]) |> Map.new()

    with {:ok, {updated, previous}} <- write_plan(subscription, new_type_uuid, payment, opts) do
      Events.broadcast_subscription_type_changed(
        updated,
        previous.subscription_type_uuid,
        new_type_uuid
      )

      if opts[:with_previous], do: {:ok, updated, previous}, else: {:ok, updated}
    end
  end

  # The lock also waits out a renewal that is charging this subscription. The type and
  # the payment method are read after it: either may have changed during the wait.
  defp write_plan(%Subscription{uuid: uuid} = subscription, new_type_uuid, payment, opts) do
    only_if = Keyword.get(opts, :only_if, fn _stored -> true end)

    unwrap_transaction(fn ->
      LockWait.limit(repo())

      stored = Subscription |> where([s], s.uuid == ^uuid) |> lock("FOR UPDATE") |> repo().one()

      cond do
        is_nil(stored) ->
          {:error, :not_found}

        Subscription.cancelled?(stored) or not only_if.(stored) ->
          {:error, :subscription_not_changeable}

        true ->
          with :ok <- ensure_payment_method_usable(stored.user_uuid, payment),
               {:ok, type} <-
                 new_type_uuid
                 |> resolve_subscription_type_uuid()
                 |> lock_subscription_type("FOR SHARE"),
               :ok <- ensure_plan_offered(type),
               :ok <- ensure_terms_as_offered(type, opts[:offered]),
               :ok <- ensure_billed_length_kept(stored, type),
               {:ok, updated} <- put_plan(stored, subscription, type, payment) do
            {:ok, {updated, stored}}
          end
      end
    end)
  end

  defp ensure_plan_offered(%SubscriptionType{active: false}),
    do: {:error, :subscription_type_inactive}

  defp ensure_plan_offered(%SubscriptionType{}), do: :ok

  defp ensure_terms_as_offered(_type, nil), do: :ok

  defp ensure_terms_as_offered(%SubscriptionType{} = type, %SubscriptionType{} = offered) do
    terms = &{&1.currency, &1.interval, &1.interval_count}

    if Decimal.equal?(type.price, offered.price) and terms.(type) == terms.(offered),
      do: :ok,
      else: {:error, :subscription_type_price_changed}
  end

  defp put_plan(stored, caller, type, payment) do
    changes =
      type
      |> plan_snapshot()
      |> Map.put(:subscription_type_uuid, type.uuid)
      |> Map.merge(payment)

    result =
      stored
      |> with_loaded_associations(caller, type)
      |> Ecto.Changeset.change(changes)
      |> repo().update()

    # Ecto drops a preloaded method that no longer matches the new uuid, so whether to
    # load the new one is read from what the caller had.
    with {:ok, updated} <- result do
      if Map.has_key?(payment, :payment_method_uuid) and
           Ecto.assoc_loaded?(caller.payment_method),
         do: {:ok, repo().preload(updated, :payment_method, force: true)},
         else: {:ok, updated}
    end
  end

  # Whether taking `type` would change the length an open period is paid for: its
  # invoice does not say the length, so the period would move by the new plan's.
  defp ensure_billed_length_kept(%Subscription{} = stored, %SubscriptionType{} = type) do
    with %Invoice{} = invoice <- SubscriptionCharge.current_period_invoice(stored),
         false <- match?({:ok, _, _}, SubscriptionCharge.billed_length(invoice)),
         %SubscriptionType{} = current <-
           stored.subscription_type_uuid &&
             repo().get(SubscriptionType, stored.subscription_type_uuid),
         false <-
           {current.interval, current.interval_count} == {type.interval, type.interval_count} do
      {:error, :period_invoice_open}
    else
      _ -> :ok
    end
  end

  # What the caller had preloaded stays preloaded, with the new plan in place of the
  # old one.
  defp with_loaded_associations(stored, caller, type) do
    loaded =
      Subscription.__schema__(:associations)
      |> Enum.reduce(stored, &carry_association(&1, &2, caller))

    case loaded.subscription_type do
      %SubscriptionType{} -> %{loaded | subscription_type: type}
      _ -> loaded
    end
  end

  # ============================================
  # SUBSCRIPTION TYPES
  # ============================================

  @doc """
  Lists all subscription types.

  ## Options

  - `:active_only` - Only return active types (default: true)
  """
  def list_subscription_types(opts \\ []) do
    active_only = Keyword.get(opts, :active_only, true)

    query =
      from(t in SubscriptionType,
        order_by: [asc: t.sort_order, asc: t.name]
      )

    query =
      if active_only do
        from(t in query, where: t.active == true)
      else
        query
      end

    repo().all(query)
  end

  @doc """
  Gets a subscription type by ID or UUID.
  """
  def get_subscription_type(id) when is_binary(id) do
    type =
      if UUIDUtils.valid?(id) do
        repo().get_by(SubscriptionType, uuid: id)
      else
        nil
      end

    case type do
      nil -> {:error, :subscription_type_not_found}
      type -> {:ok, type}
    end
  end

  def get_subscription_type(_), do: {:error, :subscription_type_not_found}

  @doc """
  Gets a subscription type by slug.
  """
  def get_subscription_type_by_slug(slug) do
    case repo().get_by(SubscriptionType, slug: slug) do
      nil -> {:error, :subscription_type_not_found}
      type -> {:ok, type}
    end
  end

  @doc """
  Creates a subscription type.
  """
  def create_subscription_type(attrs) do
    %SubscriptionType{}
    |> SubscriptionType.changeset(attrs)
    |> repo().insert()
  end

  @doc """
  Updates a subscription type.

  `interval` and `interval_count` cannot change while a subscription that is not
  cancelled is on the type: a subscription does not store them, so the change would
  alter what its price buys. The changeset carries the error on the field; make a
  new type for another interval.
  """
  def update_subscription_type(%SubscriptionType{uuid: uuid} = type, attrs) do
    changeset = SubscriptionType.changeset(type, attrs)

    unwrap_transaction(fn ->
      with {:ok, stored} <- lock_subscription_type(uuid, "FOR UPDATE"),
           :ok <- ensure_interval_free(changeset, stored) do
        # A savepoint: a taken slug leaves this transaction usable, so the
        # changeset comes back as a value.
        repo().update(changeset, mode: :savepoint)
      end
    end)
  end

  # A subscription stores its price and not its interval, so a new interval would
  # change what every subscriber's price buys. Only a change is looked at: the other
  # fields of a type in use are edited as before.
  defp ensure_interval_free(changeset, %SubscriptionType{} = stored) do
    changed =
      Enum.filter([:interval, :interval_count], fn field ->
        case Ecto.Changeset.fetch_change(changeset, field) do
          {:ok, value} -> value != Map.fetch!(stored, field)
          :error -> false
        end
      end)

    if changed != [] and subscribed_to?(stored) do
      message = Errors.message(:subscription_type_interval_in_use)

      changeset = Enum.reduce(changed, changeset, &Ecto.Changeset.add_error(&2, &1, message))
      {:error, %{changeset | action: :update}}
    else
      :ok
    end
  end

  defp subscribed_to?(%SubscriptionType{uuid: uuid}) do
    Subscription
    |> where([s], s.subscription_type_uuid == ^uuid and s.status != "cancelled")
    |> repo().exists?()
  end

  @doc """
  Moves the plan's subscribers to what the plan costs now.

  Editing a plan changes what new subscribers pay and nobody else's price: this is the
  deliberate step that moves the existing ones. Every subscription of the plan that is
  not cancelled takes its current price, name and currency, and pays them from its next
  period: an invoice already made for this one keeps its amount. **Nothing is sent to
  the subscribers**, so tell them first.

  The plan is read again, so a stale struct cannot set an old price.

  Returns `{:ok, count}` with the number of subscriptions that changed, or
  `{:error, :subscription_type_not_found}`.
  """
  @spec apply_plan_price(SubscriptionType.t()) ::
          {:ok, non_neg_integer()} | {:error, :subscription_type_not_found}
  def apply_plan_price(%SubscriptionType{uuid: uuid}) do
    with {:ok, type} <- get_subscription_type(uuid) do
      %{plan_name: name, price: price, currency: currency} = plan_snapshot(type)

      moved =
        from(s in Subscription,
          where: s.subscription_type_uuid == ^type.uuid and s.status != "cancelled",
          where: s.plan_name != ^name or s.price != ^price or s.currency != ^currency
        )

      changes = [
        plan_name: name,
        price: price,
        currency: currency,
        updated_at: UtilsDate.utc_now()
      ]

      {count, _} = LockWait.write(repo(), fn -> repo().update_all(moved, set: changes) end)

      {:ok, count}
    end
  end

  @doc """
  Deletes a subscription type.

  Types with subscriptions that are not cancelled (paused ones included: a
  resumed subscription without its plan cannot be charged) cannot be deleted.

  Decides under the type's row lock, which waits for a sign-up or a plan change that
  is taking the type.

  Returns `{:ok, type}`, `{:error, :has_active_subscriptions}`,
  `{:error, :subscription_type_not_found}` or `{:error, changeset}`.
  """
  def delete_subscription_type(%SubscriptionType{uuid: uuid}) do
    unwrap_transaction(fn ->
      with {:ok, stored} <- lock_subscription_type(uuid, "FOR UPDATE") do
        if subscribed_to?(stored),
          do: {:error, :has_active_subscriptions},
          else: repo().delete(stored)
      end
    end)
  end

  # ============================================
  # PAYMENT METHODS
  # ============================================

  @doc """
  Returns list of available payment methods for manual recording.
  Bank transfer is always available, plus any enabled providers (Stripe/PayPal/Razorpay).

  ## Examples

      iex> Billing.available_payment_methods()
      ["bank"]  # Only bank if no providers enabled

      iex> Billing.available_payment_methods()
      ["bank", "stripe", "paypal"]  # Bank + enabled providers
  """
  def available_payment_methods do
    providers = Providers.list_available_providers()
    provider_names = Enum.map(providers, &Atom.to_string/1)
    ["bank" | provider_names] |> Enum.uniq()
  end

  @doc """
  Lists saved payment methods for a user.
  """
  def list_payment_methods(user_uuid, opts \\ []) do
    query =
      from(pm in PaymentMethod,
        where: pm.user_uuid == ^user_uuid,
        order_by: [desc: pm.is_default, desc: pm.inserted_at]
      )

    query
    |> filter_payment_methods_by_status(opts)
    |> repo().all()
  end

  # An explicit `status:` filters to that exact status; otherwise
  # `active_only` (default `true`) keeps the historical active-only scoping.
  defp filter_payment_methods_by_status(query, opts) do
    cond do
      status = opts[:status] -> from(pm in query, where: pm.status == ^status)
      Keyword.get(opts, :active_only, true) -> from(pm in query, where: pm.status == "active")
      true -> query
    end
  end

  @doc """
  Gets a payment method by ID or UUID.
  """
  def get_payment_method(id) when is_binary(id) do
    if UUIDUtils.valid?(id) do
      repo().get_by(PaymentMethod, uuid: id)
    else
      nil
    end
  end

  def get_payment_method(_), do: nil

  @doc """
  Gets the default payment method for a user.
  """
  def get_default_payment_method(user_uuid) do
    from(pm in PaymentMethod,
      where: pm.user_uuid == ^user_uuid and pm.is_default == true and pm.status == "active",
      limit: 1
    )
    |> repo().one()
  end

  @doc """
  Creates a payment method record.

  Usually called after a successful setup session webhook.
  """
  def create_payment_method(attrs) do
    %PaymentMethod{}
    |> PaymentMethod.changeset(attrs)
    |> repo().insert()
  end

  @doc """
  Sets a payment method as the default for a user.

  Unsets any existing default.
  """
  def set_default_payment_method(%PaymentMethod{} = payment_method) do
    repo().transaction(fn ->
      # Unset current default
      from(pm in PaymentMethod,
        where: pm.user_uuid == ^payment_method.user_uuid and pm.is_default == true
      )
      |> repo().update_all(set: [is_default: false])

      # Set new default
      payment_method
      |> PaymentMethod.set_default_changeset()
      |> repo().update!()
    end)
  end

  @doc """
  Removes a payment method.

  Marks as removed in database. Should also delete from provider.
  """
  def remove_payment_method(%PaymentMethod{} = payment_method) do
    payment_method
    |> PaymentMethod.remove_changeset()
    |> repo().update()
  end

  # ============================================
  # CHECKOUT SESSIONS
  # ============================================

  @doc """
  Creates a checkout session for paying an invoice.

  Returns the checkout URL to redirect the user to.

  ## Parameters

  - `invoice` - The invoice to pay
  - `provider` - Payment provider atom (:stripe, :paypal, :razorpay)
  - `opts` - Options forwarded to the provider:
    - `:success_url` - URL to redirect after success (required)
    - `:cancel_url` - URL to redirect if cancelled (defaults to `:success_url`)
    - `:customer_email`, `:save_payment_method`, `:metadata` - optional, provider-dependent

  ## Examples

      {:ok, url} = Billing.create_checkout_session(invoice, :stripe, success_url: "/success")
  """
  def create_checkout_session(%Invoice{} = invoice, provider, opts \\ []) do
    # Fail fast with a clear error if the caller forgot success_url, then
    # default cancel_url to it. The provider derives amount, currency,
    # line items and metadata directly from the invoice struct, so we
    # forward the invoice itself — not a hand-built options map.
    success_url = Keyword.fetch!(opts, :success_url)
    provider_opts = Keyword.put_new(opts, :cancel_url, success_url)

    # A session for an invoice that is void (or paid) would send the customer
    # to pay for it. Checked on the stored row, before the provider call - not
    # under a lock, which must not be held across a network call.
    #
    # Nor while a payment for it is under review (held, or a charge that may have gone
    # through): the customer would pay twice.
    # The recorded sessions are asked about first, so that no second link is made
    # beside one the customer has paid through.
    with %Invoice{} = stored <- get_invoice(invoice.uuid, preload: [:user]),
         true <- Invoice.payable?(stored),
         :ok <- ensure_not_under_review(stored),
         {:ok, asked} <- CheckoutClosing.before_new_session(stored, provider),
         {:ok, session} <- Providers.create_checkout_session(provider, stored, provider_opts) do
      persist_checkout_session(stored, provider, session, asked)
    else
      {:reuse, url} -> {:ok, url}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invoice_not_payable}
    end
  end

  defp ensure_not_under_review(%Invoice{} = invoice) do
    if Invoice.payment_under_review?(invoice), do: {:error, :payment_under_review}, else: :ok
  end

  # Only hand out the URL once the locked invoice still matches the charge
  # and holds the session ID that a subsequent void needs.
  defp persist_checkout_session(invoice, provider, session, asked) do
    # A session that cannot be recorded, on a busy invoice too, is closed again.
    case LockWait.busy(fn -> record_checkout_session(invoice, provider, session, asked) end) do
      :ok ->
        {:ok, session.url}

      {:error, reason} ->
        close_orphan_session(provider, session)
        {:error, reason}
    end
  end

  # When the provider says when the session ends, so that `void_invoice/3` does
  # not try to close one that is long gone.
  defp put_session_expiry(checkout, %{expires_at: %DateTime{} = expires_at}),
    do: Map.put(checkout, "expires_at", DateTime.to_iso8601(expires_at))

  defp put_session_expiry(checkout, _session), do: checkout

  defp close_orphan_session(provider, %{id: session_id}) do
    case Providers.expire_checkout_session(provider, session_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Checkout session #{session_id} could not be recorded on its invoice and " <>
            "could not be closed: #{brief(reason)}"
        )
    end
  end

  @doc false
  # Public for the tests only: the persistence half of create_checkout_session/3.
  def record_checkout_session(%Invoice{} = invoice, provider, session, asked \\ %{}) do
    result =
      unwrap_transaction(fn ->
        LockWait.limit(repo())

        case fetch_locked_invoice(invoice) do
          nil ->
            {:error, :invoice_not_found}

          locked ->
            cond do
              not (Invoice.payable?(locked) and locked.currency == invoice.currency and
                       Decimal.equal?(
                         Invoice.remaining_amount(locked),
                         Invoice.remaining_amount(invoice)
                       )) ->
                {:error, :invoice_not_payable}

              # Held, or a charge in doubt, since the provider was asked for the session.
              Invoice.payment_under_review?(locked) ->
                {:error, :payment_under_review}

              true ->
                put_checkout_session(locked, provider, session)
            end
        end
      end)

    case result do
      {:ok, :recorded} ->
        CheckoutClosing.after_new_session(invoice, session.id, asked)

      {:error, %Ecto.Changeset{errors: errors}} ->
        {:error, errors}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # On the locked, payable row. The sessions it replaces stay on record beside it
  # until they are closed: a charge, money taken another way or another link would
  # not find them otherwise, and they could still be paid.
  defp put_checkout_session(locked, provider, session) do
    checkout =
      %{
        "provider_session_id" => session.id,
        "url" => session.url,
        "provider" => to_string(provider),
        # What the link asks for: it is handed out again only while that is what is due.
        "amount_due" => locked |> Invoice.remaining_amount() |> Decimal.to_string(),
        "currency" => locked.currency,
        "created_at" => UtilsDate.utc_now() |> DateTime.to_iso8601()
      }
      |> put_session_expiry(session)

    metadata = CheckoutClosing.replace(locked.metadata || %{}, checkout)

    case locked |> Ecto.Changeset.change(%{metadata: metadata}) |> repo().update() do
      {:ok, _invoice} -> {:ok, :recorded}
      error -> error
    end
  end

  @doc """
  Starts the online payment of an order and returns where to send the buyer.

  Finds or creates the order's open invoice, makes it payable without sending
  an email, and opens a checkout session at the provider of the order's
  payment option. Calling it again for the same order returns the same invoice
  and, while it is still live, the same session URL. Options and error reasons
  are on `PhoenixKitBilling.OrderPayment`.

  ## Examples

      {:ok, %{invoice: invoice, url: url}} =
        Billing.start_order_payment(order, success_url: "https://shop.example/orders/1")
  """
  @spec start_order_payment(Order.t() | String.t(), keyword()) ::
          {:ok, %{invoice: Invoice.t(), url: String.t()}} | {:error, term()}
  defdelegate start_order_payment(order_or_uuid, opts),
    to: PhoenixKitBilling.OrderPayment,
    as: :start

  @doc """
  Creates a setup session for saving a payment method.

  Returns the setup URL to redirect the user to.

  ## Parameters

  - `user` - The user saving the payment method, or their uuid
  - `provider` - Payment provider atom
  - `opts` - Options (`:success_url` required, `:cancel_url` defaults to it)

  Returns `{:error, :user_not_found}` when no such user exists.
  """
  def create_setup_session(user_or_uuid, provider, opts \\ []) do
    success_url = Keyword.fetch!(opts, :success_url)
    cancel_url = Keyword.get(opts, :cancel_url, success_url)

    with uuid when is_binary(uuid) <- extract_user_uuid(user_or_uuid),
         %{} = user <- Auth.get_user(uuid) do
      Providers.create_setup_session(provider, user,
        success_url: success_url,
        cancel_url: cancel_url
      )
    else
      _ -> {:error, :user_not_found}
    end
  end

  defp datetime_from_date(date) do
    DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
  end

  # ============================================
  # HELPERS
  # ============================================

  defp extract_user_uuid(%{user: %{uuid: uuid}}), do: uuid
  defp extract_user_uuid(%{uuid: uuid}) when is_binary(uuid), do: uuid
  defp extract_user_uuid(uuid) when is_binary(uuid), do: uuid
  defp extract_user_uuid(_), do: nil

  # Resolves subscription type UUID from various input types
  defp resolve_subscription_type_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> id
      :error -> nil
    end
  end

  defp resolve_subscription_type_uuid(_), do: nil

  # Like refunds, linked order transitions are silent inside the payment
  # transaction. Both callers publish the returned events after it commits.
  defp maybe_mark_linked_order_paid(%{order_uuid: nil}), do: []

  # Runs inside the caller's transaction (`mark_invoice_paid/2`,
  # `do_record_transaction/4` and `reinstate_order/3` all open one), so the
  # invoice and the order are paid together or not at all.
  #
  # The order's status is read under its row lock (step 7 of the lock order in
  # `PhoenixKitBilling.Migrations`, after the invoice row), held until that
  # transaction ends. A `reinstate_order/3` in flight holds that row: the
  # payment waits for it and pays the order it reinstated, instead of reading
  # the order as still cancelled while the reinstate, which cannot see the
  # uncommitted payment, leaves it unpaid.
  defp maybe_mark_linked_order_paid(%{order_uuid: order_uuid} = invoice) do
    # Get the primary payment method from the invoice's transactions
    invoice_with_txns = repo().preload(invoice, :transactions)
    payment_method = Invoice.primary_payment_method(invoice_with_txns)

    case lock_order_with_profile(order_uuid) do
      %Order{status: "confirmed"} = order ->
        order_paid_broadcasts(order, payment_method)

      %Order{status: status} = order when status in ["draft", "pending"] ->
        case confirm_order_transition(order) do
          {:ok, confirmed} ->
            paid_broadcasts = order_paid_broadcasts(confirmed, payment_method)
            [{:broadcast_order_confirmed, confirmed} | paid_broadcasts]

          error ->
            warn_order_untouched(order_uuid, error)
            []
        end

      _ ->
        []
    end
  end

  # With the billing profile `get_order!/1` preloads, which the broadcasts that
  # follow hand to subscribers. Returns nil where `get_order!/1` raised: ON DELETE
  # SET NULL means a vanished order has nothing to settle.
  defp lock_order_with_profile(order_uuid) do
    Order
    |> where([o], o.uuid == ^order_uuid)
    |> lock("FOR NO KEY UPDATE")
    |> preload(:billing_profile)
    |> repo().one()
  end

  defp order_paid_broadcasts(order, payment_method) do
    case pay_order(order, payment_method: payment_method) do
      {:ok, paid} ->
        [{:broadcast_order_paid, paid}]

      error ->
        warn_order_untouched(order.uuid, error)
        []
    end
  end

  # A paid invoice whose order refuses the move: the payment stands, the order
  # is left as it is, and this is the only trace. An order in the trash with an
  # open invoice should not exist; if one does (old rows, direct SQL) say so.
  defp warn_order_untouched(order_uuid, {:error, reason}) do
    Logger.warning(
      "Order #{order_uuid} not moved after the payment of its invoice: #{inspect(reason)}"
    )
  end

  defp warn_order_untouched(_order_uuid, _other), do: :ok

  # Returns the broadcasts to send once the surrounding transaction commits.
  defp maybe_mark_linked_order_refunded(%{order_uuid: nil}), do: []

  # Under the order row lock, like `maybe_mark_linked_order_paid/1`: a full
  # refund that meets a reinstate settling the order on this invoice waits for
  # it and refunds the order it paid.
  defp maybe_mark_linked_order_refunded(%{order_uuid: order_uuid}) do
    case lock_order_with_profile(order_uuid) do
      %Order{status: "paid"} = order ->
        case refund_order(order) do
          {:ok, refunded} -> [{:broadcast_order_refunded, refunded}]
          _ -> []
        end

      _ ->
        []
    end
  end

  defp handle_refund_transaction(invoice_uuid, refund_uuid) do
    invoice = get_invoice!(invoice_uuid)
    update_receipt_status(invoice)

    # If fully refunded (paid_amount = 0), mark invoice as void and order as refunded.
    # The refund that voided it is noted, so that `reverse_failed_refund/2` can undo
    # the void when that refund fails at the provider.
    cond do
      not Decimal.eq?(invoice.paid_amount, Decimal.new(0)) ->
        []

      # Void already, holding money a failed refund put back: the last refund
      # leaves it void (a void has no transition to void).
      invoice.status == "void" ->
        maybe_mark_linked_order_refunded(invoice)

      true ->
        void_by_refund(invoice, refund_uuid)
    end
  end

  defp void_by_refund(invoice, refund_uuid) do
    marker = %{"refund_uuid" => refund_uuid, "from" => invoice.status, "at" => now_iso()}

    invoice
    |> Invoice.status_changeset("void")
    |> Ecto.Changeset.put_change(
      :metadata,
      Map.put(invoice.metadata || %{}, "voided_by_refund", marker)
    )
    |> repo().update!()

    maybe_mark_linked_order_refunded(invoice)
  end

  defp get_bank_details do
    bank = Organization.get_bank_details()

    %{
      bank_name: bank["bank_name"] || "",
      iban: bank["iban"] || "",
      swift: bank["swift"] || "",
      account_holder: Settings.get_setting("billing_bank_account_holder", "")
    }
  end

  defp get_payment_terms do
    Settings.get_setting("billing_payment_terms", "Payment due within 14 days of invoice date.")
  end

  # Returns company details for email templates using consolidated Settings.
  # The address names its country, so it is formatted in the language the
  # email goes out in, not the sender's.
  defp get_company_details(user) do
    company = Organization.get_company_info()

    address =
      Gettext.with_locale(PhoenixKitBilling.Gettext, recipient_base_locale(user), fn ->
        format_company_address(company)
      end)

    %{
      name: company["name"] || "",
      address: address,
      vat: company["vat_number"] || ""
    }
  end

  # Countries whose addresses read postal code first, then the region, the
  # locality and the street, on one line: "36007, Полтавська обл., м. Полтава,
  # вул. ...". The country follows on a line of its own.
  @postal_first_countries ~w(BY KZ RU UA)

  @doc """
  Formats an address for a printed document or an email: a `company_info`
  map (`Organization.get_company_info/0`), or a billing-details snapshot —
  both carry `address_line1`, `address_line2`, `city`, `state`,
  `postal_code` and `country` (an ISO code).

  Lines are joined with `"\\n"` and blank parts left out. Most countries read
  street first:

      Narva mnt 5
      Tallinn 10117
      Estonia

  Ukraine, Russia, Belarus and Kazakhstan put the postal code, region,
  locality and street on one line:

      36007, Полтавська обл., м. Полтава, вул. Петра Юрченка, 19
      Україна

  The country is named in the current locale of this module's Gettext
  backend, falling back to its English name, then to the code itself.
  """
  def format_company_address(company_info) when is_map(company_info) do
    country = company_info["country"] || ""

    lines =
      if String.upcase(country) in @postal_first_countries do
        [
          join_present(
            [
              company_info["postal_code"],
              company_info["state"],
              company_info["city"],
              company_info["address_line1"],
              company_info["address_line2"]
            ],
            ", "
          )
        ]
      else
        [
          company_info["address_line1"],
          company_info["address_line2"],
          join_present([company_info["city"], company_info["postal_code"]], " "),
          company_info["state"]
        ]
      end

    join_present(lines ++ [country_display_name(country)], "\n")
  end

  defp join_present(parts, separator) do
    parts
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map_join(separator, &String.trim/1)
  end

  defp country_display_name(""), do: ""

  defp country_display_name(code) do
    translated_country_name(code) || CountryData.get_country_name(code) || code
  end

  # `BeamLabCountries` arrives with core (`~> 2.1` from core 3.5.0), which ships the
  # translations module; `nil` for a code it has no name for.
  defp translated_country_name(code) do
    BeamLabCountries.Translations.get_name(
      code,
      base_locale(Gettext.get_locale(PhoenixKitBilling.Gettext))
    )
  end

  @doc """
  Returns the company info map used by the printable document views
  (invoice, receipt, credit note, payment confirmation).

  Combines organization company details and bank details into a single
  map of formatted, print-ready strings.
  """
  def get_company_info do
    company = Organization.get_company_info()
    bank = Organization.get_bank_details()

    %{
      name: company["name"] || "",
      address: format_company_address(company),
      vat: company["vat_number"] || "",
      registration: company["registration_number"] || "",
      bank_name: bank["bank_name"] || "",
      bank_iban: bank["iban"] || "",
      bank_swift: bank["swift"] || ""
    }
  end

  # ============================================
  # PAYMENT OPTIONS
  # ============================================

  @doc """
  Lists all payment options.
  """
  def list_payment_options do
    PaymentOption
    |> order_by([p], [p.position, p.name])
    |> repo().all()
  end

  @doc """
  Lists active payment options for checkout.
  """
  def list_active_payment_options do
    PaymentOption
    |> where([p], p.active == true)
    |> order_by([p], [p.position, p.name])
    |> repo().all()
  end

  @doc """
  Gets a payment option by ID.
  """
  def get_payment_option(uuid) when is_binary(uuid) do
    repo().get_by(PaymentOption, uuid: uuid)
  end

  @doc """
  Gets a payment option by code.
  """
  def get_payment_option_by_code(code) when is_binary(code) do
    PaymentOption
    |> where([p], p.code == ^code)
    |> repo().one()
  end

  @doc """
  Creates a new payment option.
  """
  def create_payment_option(attrs) do
    %PaymentOption{}
    |> PaymentOption.changeset(attrs)
    |> repo().insert()
  end

  @doc """
  Updates a payment option.
  """
  def update_payment_option(%PaymentOption{} = payment_option, attrs) do
    payment_option
    |> PaymentOption.changeset(attrs)
    |> repo().update()
  end

  @doc """
  Deletes a payment option.
  """
  def delete_payment_option(%PaymentOption{} = payment_option) do
    repo().delete(payment_option)
  end

  @doc """
  Toggles the active status of a payment option.
  """
  def toggle_payment_option_active(%PaymentOption{} = payment_option) do
    update_payment_option(payment_option, %{active: !payment_option.active})
  end

  @doc """
  Checks if a payment option requires a billing profile.
  """
  def payment_option_requires_billing?(%PaymentOption{requires_billing_profile: true}), do: true
  def payment_option_requires_billing?(_), do: false

  @doc """
  Returns a changeset for tracking payment option changes.
  """
  def change_payment_option(%PaymentOption{} = payment_option, attrs \\ %{}) do
    PaymentOption.changeset(payment_option, attrs)
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
