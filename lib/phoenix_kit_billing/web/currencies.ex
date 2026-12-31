defmodule PhoenixKitBilling.Web.Currencies do
  @moduledoc """
  Currencies management LiveView for the billing module.

  Provides currency configuration interface with CRUD operations
  and bulk import from the BeamLabCountries library.
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling.Web.Authz
  import PhoenixKitWeb.Components.Core.Checkbox
  import PhoenixKitWeb.Components.Core.DecimalInput
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]
  import PhoenixKitBilling.Web.Components.SettingsTabs
  import PhoenixKitWeb.Components.Core.TableDefault
  import PhoenixKitWeb.Components.Core.TableRowMenu
  import PhoenixKitWeb.Components.Core.TimeDisplay
  import PhoenixKitWeb.Components.Core.EmptyState

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Number
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.Currency
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.Web.Trail

  @impl true
  def mount(_params, _session, socket) do
    if Billing.enabled?() do
      project_title = Settings.get_project_title()

      socket =
        socket
        |> Trail.billing(gettext("Currencies"))
        |> assign(:project_title, project_title)
        |> assign(:currencies, [])
        |> assign(:fx_rate_max_age_days, Billing.fx_rate_max_age_days())
        |> assign(:stale_currencies, [])
        |> assign(:loading, true)
        |> assign(:show_form, false)
        |> assign(:editing_currency, nil)
        |> assign(:form, nil)
        |> assign(:show_import, false)
        |> assign(:available_currencies, [])
        |> assign(:selected_imports, MapSet.new())

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, load_currencies(socket)}
  end

  defp load_currencies(socket) do
    currencies = Billing.list_currencies(order_by: [asc: :sort_order, asc: :code])
    max_age_days = Billing.fx_rate_max_age_days()
    stale_currencies = Enum.filter(currencies, &Currency.stale?(&1, max_age_days))

    socket
    |> assign(:currencies, currencies)
    |> assign(:fx_rate_max_age_days, max_age_days)
    |> assign(:stale_currencies, stale_currencies)
    |> assign(:loading, false)
  end

  # --- Toggle / Default / Refresh ---

  @impl true
  def handle_event("toggle_enabled", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_enabled", params, socket)
    end)
  end

  @impl true
  def handle_event(event, params, socket) when event in ["enable_currency", "disable_currency"] do
    Authz.authorize(socket, :manage_settings, fn -> gated_event(event, params, socket) end)
  end

  @impl true
  def handle_event("set_default", params, socket) do
    Authz.authorize(socket, :manage_settings, fn -> gated_event("set_default", params, socket) end)
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> assign(:loading, true) |> load_currencies()}
  end

  # --- Currency Form (Add / Edit) ---

  @impl true
  def handle_event("show_add_form", _params, socket) do
    changeset = Currency.changeset(%Currency{}, %{})

    {:noreply,
     socket
     |> assign(:show_form, true)
     |> assign(:editing_currency, nil)
     |> assign(:form, to_form(changeset))}
  end

  @impl true
  def handle_event("show_edit_form", %{"uuid" => uuid}, socket) do
    with_stored(socket, uuid, fn currency, _listed ->
      {:noreply,
       socket
       |> assign(:show_form, true)
       |> assign(:editing_currency, currency)
       |> assign(:form, to_form(Currency.changeset(currency, %{})))}
    end)
  end

  @impl true
  def handle_event("close_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_form, false)
     |> assign(:editing_currency, nil)
     |> assign(:form, nil)}
  end

  @impl true
  def handle_event("validate", %{"currency" => params}, socket) do
    changeset =
      (socket.assigns.editing_currency || %Currency{})
      |> Currency.changeset(normalize_currency_params(params))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :form, to_form(changeset))}
  end

  @impl true
  def handle_event("save", params, socket) do
    Authz.authorize(socket, :manage_settings, fn -> gated_event("save", params, socket) end)
  end

  # --- Delete ---

  @impl true
  def handle_event("delete_currency", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("delete_currency", params, socket)
    end)
  end

  # --- Import from BeamLabCountries ---

  @impl true
  def handle_event("show_import", _params, socket) do
    existing_codes =
      socket.assigns.currencies
      |> Enum.map(& &1.code)
      |> MapSet.new()

    # Get company country's currencies to prioritize them (primary + alternative)
    company_country_code = Settings.get_setting("billing_company_country", "")
    priority_currency_codes = get_country_currency_codes(company_country_code)

    available =
      BeamLabCountries.Currencies.all()
      |> Enum.reject(&MapSet.member?(existing_codes, &1.code))
      |> sort_currencies_with_priority(priority_currency_codes)

    {:noreply,
     socket
     |> assign(:show_import, true)
     |> assign(:available_currencies, available)
     |> assign(:selected_imports, MapSet.new())}
  end

  @impl true
  def handle_event("close_import", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_import, false)
     |> assign(:available_currencies, [])
     |> assign(:selected_imports, MapSet.new())}
  end

  @impl true
  def handle_event("toggle_import_selection", %{"code" => code}, socket) do
    selected = socket.assigns.selected_imports

    updated =
      if MapSet.member?(selected, code),
        do: MapSet.delete(selected, code),
        else: MapSet.put(selected, code)

    {:noreply, assign(socket, :selected_imports, updated)}
  end

  @impl true
  def handle_event("select_all_imports", _params, socket) do
    all_codes = MapSet.new(socket.assigns.available_currencies, & &1.code)
    {:noreply, assign(socket, :selected_imports, all_codes)}
  end

  @impl true
  def handle_event("deselect_all_imports", _params, socket) do
    {:noreply, assign(socket, :selected_imports, MapSet.new())}
  end

  @impl true
  def handle_event("import_selected", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("import_selected", params, socket)
    end)
  end

  # --- Helpers ---

  @doc "The §5 rules as `{value, label}` pairs for the form select."
  def rounding_rule_options do
    [
      {"exact", gettext("Exact — no psychological rounding")},
      {"charm_99", gettext("Charm .99 — round down to X.99")},
      {"charm_90", gettext("Charm .90 — nearest X.90")},
      {"integer", gettext("Whole units — no minor units")}
    ]
  end

  @doc "The translated label for a stored `rounding_rule` value (falls back to the raw value for an unknown rule)."
  def rounding_rule_label(rule) do
    rounding_rule_options()
    |> List.keyfind(rule, 0, {rule, rule})
    |> elem(1)
  end

  def error_to_string([]), do: ""

  def error_to_string(errors) when is_list(errors) do
    Enum.map_join(errors, ", ", fn
      {msg, opts} ->
        Enum.reduce(opts, msg, fn {key, value}, acc ->
          String.replace(acc, "%{#{key}}", to_string(value))
        end)

      msg when is_binary(msg) ->
        msg
    end)
  end

  # The form's exchange rate field is free text ("1,5" or "1.5"); normalize
  # it to a canonical dot string before it reaches `Currency.changeset/2`'s
  # `:decimal` cast, which does not understand a comma. Left untouched on
  # a blank/garbage value — the changeset already rejects those.
  defp normalize_currency_params(%{"exchange_rate" => rate} = params) when is_binary(rate) do
    case Number.parse_decimal(rate) do
      {:ok, decimal} -> Map.put(params, "exchange_rate", Decimal.to_string(decimal))
      {:error, _reason} -> params
    end
  end

  defp normalize_currency_params(params), do: params

  # Gets currency codes for a country from BeamLabCountries (primary + alternative)
  defp get_country_currency_codes(country_code)
       when is_binary(country_code) and country_code != "" do
    case BeamLabCountries.get(country_code) do
      %{currency_code: primary, alt_currency: alt} ->
        [primary, alt]
        |> Enum.reject(&(is_nil(&1) or &1 == ""))

      _ ->
        []
    end
  end

  defp get_country_currency_codes(_), do: []

  # Sorts currencies with priority currencies first, then alphabetically
  defp sort_currencies_with_priority(currencies, []) do
    Enum.sort_by(currencies, & &1.code)
  end

  defp sort_currencies_with_priority(currencies, priority_codes) when is_list(priority_codes) do
    priority_set = MapSet.new(priority_codes)
    {priority, rest} = Enum.split_with(currencies, &MapSet.member?(priority_set, &1.code))

    # Sort priority currencies in the order they appear in priority_codes
    sorted_priority =
      Enum.sort_by(priority, fn cur ->
        Enum.find_index(priority_codes, &(&1 == cur.code)) || 999
      end)

    sorted_priority ++ Enum.sort_by(rest, & &1.code)
  end

  # The switch in the table asks for the opposite of what it showed; the menu items
  # name the state.
  defp gated_event("toggle_enabled", %{"uuid" => uuid}, socket) do
    with_stored(socket, uuid, fn stored, listed ->
      set_enabled(socket, stored, !listed.enabled)
    end)
  end

  defp gated_event("enable_currency", %{"uuid" => uuid}, socket),
    do: with_stored(socket, uuid, fn stored, _listed -> set_enabled(socket, stored, true) end)

  defp gated_event("disable_currency", %{"uuid" => uuid}, socket),
    do: with_stored(socket, uuid, fn stored, _listed -> set_enabled(socket, stored, false) end)

  defp gated_event("set_default", %{"uuid" => uuid}, socket),
    do: with_stored(socket, uuid, fn stored, _listed -> make_default(socket, stored) end)

  defp gated_event("delete_currency", %{"uuid" => uuid}, socket),
    do: with_stored(socket, uuid, fn stored, _listed -> delete(socket, stored) end)

  defp gated_event("save", %{"currency" => params}, socket) do
    case socket.assigns.editing_currency do
      nil ->
        save(socket, params)

      %{uuid: uuid} = editing ->
        # It may have become the default since the form was opened, and the changeset
        # has to know. The rest stays as opened: only what the person changed is written.
        with_stored(socket, uuid, fn stored, _listed ->
          editing = %{editing | is_default: stored.is_default}
          save(assign(socket, :editing_currency, editing), params)
        end)
    end
  end

  defp gated_event("import_selected", _params, socket) do
    selected = socket.assigns.selected_imports

    to_import =
      Enum.filter(socket.assigns.available_currencies, &MapSet.member?(selected, &1.code))

    {ok_count, fail_count} =
      Enum.reduce(to_import, {0, 0}, fn cur, {ok, fail} ->
        attrs = %{
          code: cur.code,
          name: cur.name,
          symbol: cur.symbol_native,
          decimal_places: cur.decimal_digits,
          exchange_rate: "1.0",
          enabled: false
        }

        case Billing.create_currency(attrs) do
          {:ok, _} -> {ok + 1, fail}
          {:error, _} -> {ok, fail + 1}
        end
      end)

    if ok_count > 0 do
      Activity.log("billing.currency_imported",
        actor_uuid: Activity.actor_uuid(socket),
        actor_role: Activity.actor_role(socket),
        resource_type: "currency",
        metadata: %{"imported_count" => ok_count, "failed_count" => fail_count}
      )
    end

    message =
      case {ok_count, fail_count} do
        {ok, 0} -> gettext("%{count} currencies imported", count: ok)
        {0, fail} -> gettext("Import failed for %{count} currencies", count: fail)
        {ok, fail} -> gettext("%{ok} imported, %{fail} failed", ok: ok, fail: fail)
      end

    {:noreply,
     socket
     |> load_currencies()
     |> assign(:show_import, false)
     |> assign(:available_currencies, [])
     |> assign(:selected_imports, MapSet.new())
     |> put_flash(:info, message)}
  end

  defp set_enabled(socket, %{is_default: true}, false),
    do: {:noreply, refused(socket, gettext("The default currency cannot be disabled"))}

  defp set_enabled(socket, currency, enabled) do
    case Billing.update_currency(currency, %{enabled: enabled}) do
      {:ok, updated} ->
        Activity.log("billing.currency_updated",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "currency",
          resource_uuid: updated.uuid,
          metadata: %{"code" => updated.code, "enabled" => updated.enabled}
        )

        {:noreply,
         socket
         |> load_currencies()
         |> put_flash(:info, gettext("Currency updated"))}

      {:error, reason} ->
        {:noreply,
         refused(
           socket,
           gettext("Failed to update currency: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  defp make_default(socket, currency) do
    case Billing.set_default_currency(currency) do
      {:ok, updated} ->
        Activity.log("billing.currency_set_default",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "currency",
          resource_uuid: updated.uuid,
          metadata: %{"code" => updated.code}
        )

        {:noreply,
         socket
         |> load_currencies()
         |> put_flash(:info, gettext("%{code} set as default currency", code: currency.code))}

      {:error, reason} ->
        {:noreply,
         refused(
           socket,
           gettext("Failed to set default currency: %{reason}", reason: Errors.message(reason))
         )}
    end
  end

  defp save(socket, params) do
    params = normalize_currency_params(params)

    result =
      case socket.assigns.editing_currency do
        nil -> Billing.create_currency(params)
        currency -> Billing.update_currency(currency, params)
      end

    case result do
      {:ok, currency} ->
        action =
          if socket.assigns.editing_currency,
            do: "billing.currency_updated",
            else: "billing.currency_created"

        Activity.log(action,
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "currency",
          resource_uuid: currency.uuid,
          metadata: %{"code" => currency.code}
        )

        message =
          if socket.assigns.editing_currency,
            do: gettext("Currency updated successfully"),
            else: gettext("Currency created successfully")

        {:noreply,
         socket
         |> load_currencies()
         |> assign(:show_form, false)
         |> assign(:editing_currency, nil)
         |> assign(:form, nil)
         |> put_flash(:info, message)}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  defp delete(socket, currency) do
    case Billing.delete_currency(currency) do
      {:ok, _currency} ->
        Activity.log("billing.currency_deleted",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "currency",
          resource_uuid: currency.uuid,
          metadata: %{"code" => currency.code}
        )

        {:noreply,
         socket
         |> load_currencies()
         |> put_flash(:info, gettext("%{code} deleted", code: currency.code))}

      {:error, :is_default} ->
        {:noreply, refused(socket, gettext("Cannot delete the default currency"))}

      {:error, :currency_in_use} ->
        {:noreply,
         refused(socket, gettext("Cannot delete currency — it is used by existing orders"))}

      {:error, _other} ->
        {:noreply, refused(socket, gettext("Failed to delete currency"))}
    end
  end

  # `fun` gets the currency as it is stored and as the list showed it: another admin may
  # have changed or deleted it since the list was read.
  defp with_stored(socket, uuid, fun) do
    listed = Enum.find(socket.assigns.currencies, &(&1.uuid == uuid))
    stored = listed && Billing.get_currency(uuid)

    if stored do
      fun.(stored, listed)
    else
      socket =
        socket
        |> assign(:show_form, false)
        |> assign(:editing_currency, nil)
        |> assign(:form, nil)

      {:noreply, refused(socket, Errors.message(:not_found))}
    end
  end

  # The list is read again after every refusal.
  defp refused(socket, message), do: socket |> load_currencies() |> put_flash(:error, message)

  # A new base currency recalculates every rate and converts no stored price: a
  # plan with no currency of its own then charges the same number in the new one.
  def set_default_confirm(currency) do
    gettext(
      "Make %{code} the base currency? Every exchange rate is recalculated against it; stored prices are not converted.",
      code: currency.code
    )
  end
end
