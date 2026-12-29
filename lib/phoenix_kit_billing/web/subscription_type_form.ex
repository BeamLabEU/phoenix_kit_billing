defmodule PhoenixKitBilling.Web.SubscriptionTypeForm do
  @moduledoc """
  Subscription type form LiveView for creating and editing subscription types.
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling.Web.Authz
  import PhoenixKitWeb.Components.Core.Checkbox
  import PhoenixKitWeb.Components.Core.DecimalInput
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitWeb.Components.Core.Input
  import PhoenixKitWeb.Components.Core.Select
  import PhoenixKitWeb.Components.Core.Textarea
  import PhoenixKitBilling.Web.Components.CurrencyDisplay

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Number
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.SubscriptionType
  alias PhoenixKitBilling.Web.CurrencySelect
  alias PhoenixKitBilling.Web.Trail

  @currency_options Enum.map(~w(EUR USD GBP INR), &{&1, &1})

  @impl true
  def mount(params, session, socket) do
    # No tab names this page, so core's route gate admits any "billing"
    # holder; the page itself checks the capability its records need.
    Authz.authorize_mount(socket, :manage_subscriptions, fn ->
      do_mount(params, session, socket)
    end)
  end

  defp do_mount(params, _session, socket) do
    if Billing.enabled?() do
      project_title = Settings.get_project_title()
      # §3.3: base = is_default row (billing_default_currency is no longer read)
      default_currency = (Billing.get_base_currency() || %{code: nil}).code

      {type, mode} =
        case params do
          %{"id" => id} ->
            case Billing.get_subscription_type(id) do
              {:ok, type} -> {type, :edit}
              {:error, _} -> {nil, :not_found}
            end

          _ ->
            {%SubscriptionType{
               currency: default_currency,
               interval: "month",
               interval_count: 1,
               active: true
             }, :new}
        end

      if type do
        changeset = SubscriptionType.changeset(type, %{})

        socket =
          socket
          |> assign_trail(type, mode)
          |> assign(:project_title, project_title)
          |> assign(:mode, mode)
          |> assign(:subscription_type, type)
          |> assign(:currency_options, currency_options(type.currency))
          |> assign(:changeset, changeset)
          |> assign(:features_input, format_features(type.features))
          |> assign(:form, to_form(changeset))

        {:ok, socket}
      else
        {:ok,
         socket
         |> put_flash(:error, gettext("Subscription type not found"))
         |> push_navigate(to: Routes.path("/admin/billing/subscription-types"))}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  # The type's own currency (a new type's is the base one) is offered too, when
  # it is not among these.
  defp currency_options(nil), do: @currency_options

  defp currency_options(code),
    do: CurrencySelect.keep(@currency_options, {code, code})

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, socket}
  end

  # A type has no page of its own, so on the edit page its crumb is text.
  defp assign_trail(socket, _type, :new),
    do: Trail.billing(socket, gettext("New subscription type"), [Trail.subscription_types()])

  defp assign_trail(socket, type, :edit),
    do:
      Trail.billing(socket, gettext("Edit"), [Trail.subscription_types(), Trail.crumb(type.name)])

  @impl true
  def handle_event("validate", %{"subscription_type" => params}, socket) do
    params = process_params(params, socket.assigns.features_input)

    changeset =
      socket.assigns.subscription_type
      |> form_changeset(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :form, to_form(changeset))}
  end

  @impl true
  def handle_event("update_features", %{"features" => features}, socket) do
    {:noreply, assign(socket, :features_input, features)}
  end

  @impl true
  def handle_event("save", params, socket) do
    Authz.authorize(socket, :manage_subscriptions, fn -> gated_event("save", params, socket) end)
  end

  defp process_params(params, features_input) do
    # Parse features from textarea (one per line)
    features =
      features_input
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    # Parse price from string to decimal. On garbage input, pass the raw
    # string through so Ecto's own :decimal cast rejects it as a normal
    # changeset error instead of `Decimal.new/1` raising.
    price =
      case params["price"] do
        "" -> nil
        nil -> nil
        p when is_binary(p) -> normalize_price(p)
        p -> p
      end

    params
    |> Map.put("features", features)
    |> Map.put("price", price)
    |> drop_blank_currency()
  end

  # The select's empty option is no answer. `cast/3` would read it as the schema's
  # default currency, so it is left out: a stored type keeps its own.
  defp drop_blank_currency(%{"currency" => currency} = params) when is_binary(currency) do
    if String.trim(currency) == "", do: Map.delete(params, "currency"), else: params
  end

  defp drop_blank_currency(params), do: params

  # A type that has no currency yet (no base currency is set) needs one from the
  # form, or the database would fill in its own default.
  defp form_changeset(type, params) do
    type
    |> SubscriptionType.changeset(params)
    |> Ecto.Changeset.validate_required([:currency])
  end

  defp normalize_price(p) do
    case Number.parse_decimal(p) do
      {:ok, decimal} -> decimal
      {:error, _reason} -> p
    end
  end

  defp format_features(nil), do: ""
  defp format_features(features) when is_list(features), do: Enum.join(features, "\n")
  defp format_features(_), do: ""

  defp type_saved_message(:new), do: gettext("Subscription type created successfully")
  defp type_saved_message(:edit), do: gettext("Subscription type updated successfully")

  @doc false
  def interval_phrase("day", 1), do: ngettext("per day", "per day", 1)

  def interval_phrase("day", n),
    do: ngettext("per %{count} days", "per %{count} days", n, count: n)

  def interval_phrase("week", 1), do: ngettext("per week", "per week", 1)

  def interval_phrase("week", n),
    do: ngettext("per %{count} weeks", "per %{count} weeks", n, count: n)

  def interval_phrase("month", 1), do: ngettext("per month", "per month", 1)

  def interval_phrase("month", n),
    do: ngettext("per %{count} months", "per %{count} months", n, count: n)

  def interval_phrase("year", 1), do: ngettext("per year", "per year", 1)

  def interval_phrase("year", n),
    do: ngettext("per %{count} years", "per %{count} years", n, count: n)

  def interval_phrase(other, n), do: "#{n} #{other}(s)"

  # Form params arrive as strings on validate; ngettext requires an integer
  # count. Falls back to 1 for blank/invalid input.
  @doc false
  def normalize_count(n) when is_integer(n) and n > 0, do: n

  def normalize_count(n) when is_binary(n) do
    case Integer.parse(n) do
      {int, _} when int > 0 -> int
      _ -> 1
    end
  end

  def normalize_count(_), do: 1

  # The amount the preview shows, nil for none. A rejected field keeps what was
  # typed: "Infinity" among it, which formatting raises on.
  @doc false
  def preview_price(value) do
    case Number.parse_decimal(value) do
      {:ok, price} -> price
      {:error, _reason} -> nil
    end
  end

  # The day count of the preview's trial badge, nil for no badge. A rejected field
  # keeps what was typed, so this sees any string.
  @doc false
  def preview_trial_days(n) when is_integer(n) and n > 0, do: n

  def preview_trial_days(n) when is_binary(n) do
    case Integer.parse(n) do
      {int, ""} when int > 0 -> int
      _ -> nil
    end
  end

  def preview_trial_days(_), do: nil

  # A type stored with a longer trial than the limit keeps it: with the limit on the
  # input the browser would not submit the form at all.
  def max_trial_days(%{trial_days: stored}),
    do: max(SubscriptionType.max_trial_days(), stored || 0)

  defp save_type(socket, params) do
    changeset =
      socket.assigns.subscription_type
      |> form_changeset(params)
      |> require_offered_currency(socket.assigns.currency_options)

    cond do
      Keyword.has_key?(changeset.errors, :currency) ->
        {:error, Map.put(changeset, :action, :validate)}

      socket.assigns.mode == :new ->
        # A currency the params lack is the one the form holds, not the database's.
        currency = Ecto.Changeset.get_field(changeset, :currency)
        Billing.create_subscription_type(Map.put_new(params, "currency", currency))

      true ->
        Billing.update_subscription_type(socket.assigns.subscription_type, params)
    end
  end

  # Only a currency the form offers is taken: the context checks the format alone.
  defp require_offered_currency(changeset, options) do
    Ecto.Changeset.validate_change(changeset, :currency, fn :currency, code ->
      if CurrencySelect.unlisted?(options, code), do: [currency: "is invalid"], else: []
    end)
  end

  defp gated_event("save", %{"subscription_type" => params}, socket) do
    params = process_params(params, socket.assigns.features_input)

    case save_type(socket, params) do
      {:ok, type} ->
        action =
          if socket.assigns.mode == :new,
            do: "billing.subscription_type_created",
            else: "billing.subscription_type_updated"

        Activity.log(action,
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "subscription_type",
          resource_uuid: type.uuid,
          metadata: %{"active" => type.active}
        )

        {:noreply,
         socket
         |> put_flash(:info, type_saved_message(socket.assigns.mode))
         |> push_navigate(to: Routes.path("/admin/billing/subscription-types"))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> flash_currency_error(changeset)
         |> assign(:form, to_form(changeset))}

      {:error, :subscription_type_not_found = reason} ->
        {:noreply,
         socket
         |> put_flash(:error, Errors.message(reason))
         |> push_navigate(to: Routes.path("/admin/billing/subscription-types"))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Failed to save subscription type: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  # The field's own error is not shown for a select left untouched.
  defp flash_currency_error(socket, changeset) do
    if Keyword.has_key?(changeset.errors, :currency),
      do: put_flash(socket, :error, gettext("Select a currency...")),
      else: socket
  end
end
