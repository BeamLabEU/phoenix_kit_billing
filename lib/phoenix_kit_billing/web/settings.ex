defmodule PhoenixKitBilling.Web.Settings do
  @moduledoc """
  Billing settings LiveView for the billing module.

  Provides configuration interface for billing module settings.
  Company and bank information is now managed in Organization Settings.
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  import PhoenixKitWeb.Components.Core.Checkbox
  import PhoenixKitWeb.Components.Core.DecimalInput
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitBilling.Web.Components.SettingsTabs

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.CountryData
  alias PhoenixKit.Utils.Number
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.DocumentBranding
  alias PhoenixKitBilling.TaxRate
  alias PhoenixKitBilling.Web.Authz
  alias PhoenixKitBilling.Web.Trail
  alias PhoenixKitWeb.Actor
  alias PhoenixKitWeb.Live.Settings.Organization

  @impl true
  def mount(_params, _session, socket) do
    project_title = Settings.get_project_title()
    billing_enabled = Billing.enabled?()

    socket =
      socket
      |> Trail.settings(gettext("Billing"))
      |> assign(:project_title, project_title)
      |> assign(:billing_enabled, billing_enabled)
      |> assign(:show_media_selector, false)
      |> assign(:branding_scope_folder, nil)
      |> load_settings()
      |> load_document_settings()

    {:ok, socket}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, socket}
  end

  defp load_settings(socket) do
    # Get company info from Organization settings (with fallback to legacy keys)
    company_info = Organization.get_company_info()
    bank_details = Organization.get_bank_details()
    company_country = company_info["country"] || ""

    socket
    # General settings
    #
    # §3.3: the shop's base currency is the `is_default` row of
    # phoenix_kit_currencies (PhoenixKitBilling.get_base_currency/0), set
    # via the currencies admin page — NOT this settings form.
    # `billing_default_currency` used to back a "Default Currency" select
    # here that wrote a setting nothing else read even before this change
    # (§2.3); the select and its write are removed together with this
    # assign rather than left pointing at a dead value.
    |> assign(:invoice_prefix, Settings.get_setting("billing_invoice_prefix", "INV"))
    |> assign(:order_prefix, Settings.get_setting("billing_order_prefix", "ORD"))
    |> assign(:receipt_prefix, Settings.get_setting("billing_receipt_prefix", "RCP"))
    |> assign(:invoice_due_days, Settings.get_setting("billing_invoice_due_days", "14"))
    |> assign(:tax_enabled, Settings.get_setting("billing_tax_enabled", "false") == "true")
    |> assign_stored_tax_rate(Settings.get_setting("billing_default_tax_rate", "0"))
    # Company info (from consolidated source)
    |> assign(:company_info, company_info)
    |> assign(:company_address_formatted, Billing.format_company_address(company_info))
    |> assign(:company_country_name, get_country_name(company_country))
    |> assign(:company_country, company_country)
    # For suggested tax rate
    |> assign_suggested_tax_rate()
    # Bank details (from consolidated source)
    |> assign(:bank_details, bank_details)
  end

  # A stored rate nothing can read is shown as it is, with the error at the field.
  # One that reads but would not pass the form ("20%") is shown as its number.
  defp assign_stored_tax_rate(socket, stored) do
    {shown, error} =
      case {TaxRate.parse_stored(stored), TaxRate.parse(stored)} do
        {:error, _} ->
          {stored,
           gettext(
             "The saved tax rate cannot be read, so subscriptions and checkout charge no tax. Enter a number from 0 to 100."
           )}

        {{:ok, percent}, {:error, :invalid}} ->
          {Decimal.to_string(percent, :normal), nil}

        _ ->
          {stored, nil}
      end

    socket
    |> assign(:tax_rate, shown)
    |> assign(:tax_rate_error, error)
  end

  # The printed-documents card keeps its own state: a logo picked or text
  # typed there stays until that card is saved, whatever the general form
  # does meanwhile.
  defp load_document_settings(socket) do
    socket
    |> assign(:document_logo_uuid, Settings.get_setting(DocumentBranding.logo_key(), "") || "")
    |> assign(:document_footer, DocumentBranding.footer_text())
  end

  # Helper to get country name from code
  defp get_country_name(""), do: ""
  defp get_country_name(nil), do: ""

  defp get_country_name(country_code) do
    case BeamLabCountries.get(country_code) do
      nil -> country_code
      country -> country.name
    end
  end

  @impl true
  def handle_event("save_documents", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_documents", params, socket)
    end)
  end

  # The library can upload files, so it opens only for an operator who may
  # save what is picked from it.
  @impl true
  def handle_event("open_document_logo_selector", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("open_document_logo_selector", params, socket)
    end)
  end

  # Writes nothing: keeps the typed text, so a re-render does not reset it.
  @impl true
  def handle_event("change_documents", %{"document_footer" => text}, socket)
      when is_binary(text) do
    {:noreply, assign(socket, :document_footer, text)}
  end

  def handle_event("change_documents", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("clear_document_logo", _params, socket) do
    {:noreply, assign(socket, :document_logo_uuid, "")}
  end

  @impl true
  def handle_event("save_general", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_general", params, socket)
    end)
  end

  @impl true
  def handle_event("tax_rate_changed", %{"tax_rate" => tax_rate}, socket) do
    current_rate = parse_tax_rate(tax_rate)
    country_code = socket.assigns.company_country

    suggested_rate =
      if country_code != "" do
        rate = CountryData.get_standard_vat_percent(country_code)
        if rate == current_rate, do: nil, else: rate
      else
        nil
      end

    {:noreply,
     socket
     |> assign(:tax_rate, tax_rate)
     |> clear_tax_rate_error(tax_rate)
     |> assign(:suggested_tax_rate, suggested_rate)}
  end

  @impl true
  def handle_event("apply_suggested_tax", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("apply_suggested_tax", params, socket)
    end)
  end

  # The error stays until what is typed could be saved.
  defp clear_tax_rate_error(socket, typed) do
    case tax_rate_to_save(typed) do
      {:ok, _rate} -> assign(socket, :tax_rate_error, nil)
      {:error, _reason} -> socket
    end
  end

  # Suggested tax rate helper

  defp assign_suggested_tax_rate(socket) do
    country_code = socket.assigns.company_country
    current_rate = parse_tax_rate(socket.assigns.tax_rate)

    suggested_rate =
      if country_code != "" do
        rate = CountryData.get_standard_vat_percent(country_code)
        # Hide suggestion if it matches current rate
        if rate == current_rate, do: nil, else: rate
      else
        nil
      end

    assign(socket, :suggested_tax_rate, suggested_rate)
  end

  defp parse_tax_rate(rate) when is_binary(rate) do
    case Number.parse_decimal(rate) do
      {:ok, decimal} ->
        value = Decimal.to_float(decimal)
        if value == trunc(value), do: trunc(value), else: value

      {:error, _reason} ->
        0
    end
  end

  defp parse_tax_rate(rate) when is_number(rate), do: rate
  defp parse_tax_rate(_), do: 0

  @prefix_params [
    {"billing_invoice_prefix", "invoice_prefix"},
    {"billing_order_prefix", "order_prefix"},
    {"billing_receipt_prefix", "receipt_prefix"}
  ]

  # A blank prefix would number documents "-2026-0001".
  defp validate_prefixes(params) do
    Enum.reduce_while(@prefix_params, {:ok, []}, fn {key, param}, {:ok, acc} ->
      case params[param] do
        value when is_binary(value) ->
          case String.trim(value) do
            "" -> {:halt, {:error, :blank_prefix}}
            trimmed -> {:cont, {:ok, acc ++ [{key, trimmed}]}}
          end

        _ ->
          {:halt, {:error, :blank_prefix}}
      end
    end)
  end

  # The input says 1-90; `get_config/0` reads the value as a whole number.
  defp validate_due_days(days) when is_binary(days) do
    case Integer.parse(String.trim(days)) do
      {n, ""} when n in 1..90 -> {:ok, Integer.to_string(n)}
      _ -> {:error, :invalid_due_days}
    end
  end

  defp validate_due_days(_days), do: {:error, :invalid_due_days}

  defp general_error(:out_of_range), do: gettext("Tax rate must be between 0 and 100")

  defp general_error(:not_a_tax_rate),
    do: gettext("Tax rate must be a number from 0 to 100")

  defp general_error(:too_precise),
    do: gettext("Tax rate takes at most two decimal places")

  defp general_error(:blank_prefix), do: gettext("Number prefixes cannot be blank")

  defp general_error(:invalid_due_days),
    do: gettext("Invoice due days must be a whole number from 1 to 90")

  # Stored as a plain setting string and read back by `TaxRate`. A comma is stored as
  # a dot; blank stays blank and taxes nothing. Anything else that is not a number from
  # 0 to 100 is refused: the field is `type="text"`, so no browser check stands before
  # this one. So is a third decimal place, which the rate column of an order or invoice
  # cannot hold; a rate already stored with one is still read as it is.
  defp normalize_tax_rate(rate) when is_binary(rate) do
    case TaxRate.parse(rate) do
      {:ok, %Decimal{exp: exp}} when exp < -2 -> {:error, :too_precise}
      {:ok, decimal} -> {:ok, Decimal.to_string(decimal, :normal)}
      {:error, :empty} -> {:ok, rate}
      {:error, reason} when reason in [:below_min, :above_max] -> {:error, :out_of_range}
      {:error, _reason} -> {:error, :not_a_tax_rate}
    end
  end

  defp normalize_tax_rate(rate), do: {:ok, rate}

  # The rate goes with the whole general form, so a stored third decimal place, which
  # core's organization page can write too, must not stop a prefix from being saved:
  # it is left unwritten when what was typed equals it. Read past the cache, which is
  # each node's own and can hold what another node has since changed.
  defp tax_rate_to_save(typed) do
    case normalize_tax_rate(typed) do
      {:error, :too_precise} = refused ->
        if left_as_stored?(typed), do: {:ok, :unchanged}, else: refused

      other ->
        other
    end
  end

  defp left_as_stored?(typed) do
    stored = Settings.get_setting("billing_default_tax_rate", "0")

    with {:ok, typed_percent} <- TaxRate.parse(typed),
         {:ok, stored_percent} <- TaxRate.parse_stored(stored) do
      Decimal.equal?(typed_percent, stored_percent)
    else
      _ -> false
    end
  end

  # What the field says of the rate typed, whatever else refused the save.
  defp tax_rate_field_error(typed) do
    case tax_rate_to_save(typed) do
      {:ok, _rate} -> nil
      {:error, reason} -> general_error(reason)
    end
  end

  defp tax_rate_setting(:unchanged), do: []
  defp tax_rate_setting(rate), do: [{"billing_default_tax_rate", rate}]

  defp gated_event("save_general", params, socket) do
    # Convert checkbox value to "true"/"false" string
    tax_enabled = if params["tax_enabled"] == "true", do: "true", else: "false"

    with {:ok, prefixes} <- validate_prefixes(params),
         {:ok, due_days} <- validate_due_days(params["invoice_due_days"]),
         {:ok, tax_rate} <- tax_rate_to_save(params["tax_rate"]) do
      # §3.3: no "default currency" setting is written here anymore — the
      # base currency is the currencies admin page's is_default row.
      settings =
        prefixes ++
          [
            {"billing_invoice_due_days", due_days},
            {"billing_tax_enabled", tax_enabled}
          ] ++ tax_rate_setting(tax_rate)

      failed =
        Enum.reject(settings, fn {key, value} ->
          match?({:ok, _}, Settings.update_setting(key, value))
        end)

      socket = load_settings(socket)

      if failed == [] do
        {:noreply, put_flash(socket, :info, gettext("General settings saved"))}
      else
        {:noreply, put_flash(socket, :error, gettext("Some settings could not be saved"))}
      end
    else
      {:error, reason} ->
        # Nothing is persisted — same outcome the browser's native min/max
        # validation produced before the tax rate became a `<.decimal_input>`.
        # Re-assign every submitted field: load_settings/1 (which would
        # normally refresh all of them from the DB) is skipped here since
        # nothing was saved, so without this the rest of the form would
        # silently revert to stale server values on a rejected submit.
        {:noreply,
         socket
         |> assign(:invoice_prefix, params["invoice_prefix"])
         |> assign(:order_prefix, params["order_prefix"])
         |> assign(:receipt_prefix, params["receipt_prefix"])
         |> assign(:invoice_due_days, params["invoice_due_days"])
         |> assign(:tax_enabled, tax_enabled == "true")
         |> assign(:tax_rate, params["tax_rate"])
         |> assign(:tax_rate_error, tax_rate_field_error(params["tax_rate"]))
         |> put_flash(:error, general_error(reason))}
    end
  end

  # The logo is picked into an assign and saved here with the text, in one
  # transaction: both or neither. A text longer than a setting holds is
  # refused before anything is written, and stays in the form.
  defp gated_event("save_documents", params, socket) do
    footer =
      case params["document_footer"] do
        text when is_binary(text) -> String.trim(text)
        _ -> socket.assigns.document_footer
      end

    max = DocumentBranding.footer_max_length()

    cond do
      String.length(footer) > max ->
        {:noreply,
         socket
         |> assign(:document_footer, footer)
         |> put_flash(
           :error,
           gettext("The footer text is too long: at most %{max} characters.", max: max)
         )}

      match?(
        {:ok, _},
        Settings.update_settings_batch(
          document_changes(%{
            DocumentBranding.logo_key() => socket.assigns.document_logo_uuid,
            DocumentBranding.footer_key() => footer
          })
        )
      ) ->
        {:noreply,
         socket
         |> load_document_settings()
         |> put_flash(:info, gettext("Document settings saved"))}

      true ->
        {:noreply,
         socket
         |> assign(:document_footer, footer)
         |> put_flash(:error, gettext("Document settings could not be saved"))}
    end
  end

  defp gated_event("open_document_logo_selector", _params, socket) do
    {:noreply,
     socket
     |> assign(
       :branding_scope_folder,
       PhoenixKit.UploadsParentFolder.resolve(:branding, Actor.uuid(socket), nil)
     )
     |> assign(:show_media_selector, true)}
  end

  defp gated_event("apply_suggested_tax", _params, socket) do
    case socket.assigns.suggested_tax_rate do
      nil ->
        {:noreply, socket}

      rate ->
        {:noreply,
         socket
         |> assign(:tax_rate, to_string(rate))
         |> assign(:tax_rate_error, nil)
         |> assign(:suggested_tax_rate, nil)}
    end
  end

  # Core refuses to create a setting with an empty value; a value that is
  # empty and already unset needs no write.
  defp document_changes(values) do
    Map.reject(values, fn {key, value} ->
      value == "" and (Settings.get_setting(key, "") || "") == ""
    end)
  end

  # The media library's picker reports to this LiveView.
  @impl true
  def handle_info({:media_selected, file_uuids}, socket) do
    {:noreply,
     socket
     |> assign(:document_logo_uuid, List.first(file_uuids) || "")
     |> assign(:show_media_selector, false)}
  end

  def handle_info({:media_selector_closed}, socket) do
    {:noreply, assign(socket, :show_media_selector, false)}
  end
end
