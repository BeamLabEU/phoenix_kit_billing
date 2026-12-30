defmodule PhoenixKitBilling.Web.ProviderSettings do
  @moduledoc """
  Payment provider settings LiveView for the billing module.

  Provides configuration interface for Stripe, PayPal, Razorpay, and EveryPay
  payment providers.
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  alias PhoenixKitBilling.Web.Authz
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitBilling.Web.Components.SettingsTabs

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Providers
  alias PhoenixKitBilling.Web.Trail

  # What "Clear credentials" deletes, per provider: every key the save form writes
  # except the mode.
  @credential_keys %{
    "stripe" =>
      ~w(billing_stripe_secret_key billing_stripe_publishable_key billing_stripe_webhook_secret),
    "paypal" =>
      ~w(billing_paypal_client_id billing_paypal_client_secret billing_paypal_webhook_id),
    "razorpay" =>
      ~w(billing_razorpay_key_id billing_razorpay_key_secret billing_razorpay_webhook_secret),
    "everypay" =>
      ~w(billing_everypay_api_username billing_everypay_api_secret billing_everypay_account_name
         billing_everypay_account_currency)
  }

  @impl true
  def mount(_params, _session, socket) do
    if Billing.enabled?() do
      project_title = Settings.get_project_title()

      socket =
        socket
        |> Trail.settings(gettext("Providers"), [Trail.billing_settings()])
        |> assign(:project_title, project_title)
        |> load_provider_settings()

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
    {:noreply, socket}
  end

  defp load_provider_settings(socket) do
    socket
    # Stripe settings
    |> assign(:stripe_enabled, Settings.get_setting("billing_stripe_enabled", "false") == "true")
    |> assign(:stripe_secret_key, Settings.get_setting("billing_stripe_secret_key", ""))
    |> assign(:stripe_publishable_key, Settings.get_setting("billing_stripe_publishable_key", ""))
    |> assign(:stripe_webhook_secret, Settings.get_setting("billing_stripe_webhook_secret", ""))
    |> assign(:stripe_webhook_url, Routes.url("/webhooks/billing/stripe"))
    # PayPal settings
    |> assign(:paypal_enabled, Settings.get_setting("billing_paypal_enabled", "false") == "true")
    |> assign(:paypal_client_id, Settings.get_setting("billing_paypal_client_id", ""))
    |> assign(:paypal_client_secret, Settings.get_setting("billing_paypal_client_secret", ""))
    |> assign(:paypal_webhook_id, Settings.get_setting("billing_paypal_webhook_id", ""))
    |> assign(:paypal_mode, Settings.get_setting("billing_paypal_mode", "sandbox"))
    |> assign(:paypal_webhook_url, Routes.url("/webhooks/billing/paypal"))
    # Razorpay settings
    |> assign(
      :razorpay_enabled,
      Settings.get_setting("billing_razorpay_enabled", "false") == "true"
    )
    |> assign(:razorpay_key_id, Settings.get_setting("billing_razorpay_key_id", ""))
    |> assign(:razorpay_key_secret, Settings.get_setting("billing_razorpay_key_secret", ""))
    |> assign(
      :razorpay_webhook_secret,
      Settings.get_setting("billing_razorpay_webhook_secret", "")
    )
    |> assign(:razorpay_webhook_url, Routes.url("/webhooks/billing/razorpay"))
    # EveryPay settings
    |> assign(
      :everypay_enabled,
      Settings.get_setting("billing_everypay_enabled", "false") == "true"
    )
    |> assign(:everypay_api_username, Settings.get_setting("billing_everypay_api_username", ""))
    |> assign(:everypay_api_secret, Settings.get_setting("billing_everypay_api_secret", ""))
    |> assign(:everypay_account_name, Settings.get_setting("billing_everypay_account_name", ""))
    |> assign(:everypay_mode, Settings.get_setting("billing_everypay_mode", "test"))
    |> assign_everypay_currency(Settings.get_setting("billing_everypay_account_currency", ""))
    |> assign(:everypay_webhook_url, Routes.url("/webhooks/billing/everypay"))
    # Provider availability
    |> assign(:available_providers, Providers.list_available_providers())
  end

  @impl true
  def handle_event("toggle_stripe", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_stripe", params, socket)
    end)
  end

  @impl true
  def handle_event("save_stripe", params, socket) do
    Authz.authorize(socket, :manage_settings, fn -> gated_event("save_stripe", params, socket) end)
  end

  @impl true
  def handle_event("toggle_paypal", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_paypal", params, socket)
    end)
  end

  @impl true
  def handle_event("save_paypal", params, socket) do
    Authz.authorize(socket, :manage_settings, fn -> gated_event("save_paypal", params, socket) end)
  end

  @impl true
  def handle_event("toggle_razorpay", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_razorpay", params, socket)
    end)
  end

  @impl true
  def handle_event("save_razorpay", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_razorpay", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_everypay", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_everypay", params, socket)
    end)
  end

  @impl true
  def handle_event("save_everypay", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_everypay", params, socket)
    end)
  end

  @impl true
  def handle_event("clear_credentials", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("clear_credentials", params, socket)
    end)
  end

  # Helper to mask sensitive keys
  def mask_key(nil), do: ""
  def mask_key(""), do: ""

  def mask_key(key) when is_binary(key) do
    len = String.length(key)

    if len > 8 do
      String.slice(key, 0, 4) <> String.duplicate("•", len - 8) <> String.slice(key, -4, 4)
    else
      String.duplicate("•", len)
    end
  end

  def has_credentials?(key) when is_binary(key), do: key != ""
  def has_credentials?(_), do: false

  defp gated_event("toggle_stripe", _params, socket) do
    new_enabled = !socket.assigns.stripe_enabled
    Settings.update_setting("billing_stripe_enabled", to_string(new_enabled))

    {:noreply,
     socket
     |> assign(:stripe_enabled, new_enabled)
     |> assign(:available_providers, Providers.list_available_providers())
     |> put_flash(
       :info,
       if(new_enabled, do: gettext("Stripe enabled"), else: gettext("Stripe disabled"))
     )}
  end

  defp gated_event("save_stripe", params, socket) do
    credentials = [
      {"billing_stripe_secret_key", params["secret_key"]},
      {"billing_stripe_publishable_key", params["publishable_key"]},
      {"billing_stripe_webhook_secret", params["webhook_secret"]}
    ]

    save_provider_settings(socket, blank_kept(credentials), gettext("Stripe settings saved"))
  end

  defp gated_event("toggle_paypal", _params, socket) do
    new_enabled = !socket.assigns.paypal_enabled
    Settings.update_setting("billing_paypal_enabled", to_string(new_enabled))

    {:noreply,
     socket
     |> assign(:paypal_enabled, new_enabled)
     |> assign(:available_providers, Providers.list_available_providers())
     |> put_flash(
       :info,
       if(new_enabled, do: gettext("PayPal enabled"), else: gettext("PayPal disabled"))
     )}
  end

  defp gated_event("save_paypal", params, socket) do
    credentials = [
      {"billing_paypal_client_id", params["client_id"]},
      {"billing_paypal_client_secret", params["client_secret"]},
      {"billing_paypal_webhook_id", params["webhook_id"]}
    ]

    always = [
      {"billing_paypal_mode", params["mode"] || "sandbox"}
    ]

    save_provider_settings(
      socket,
      always ++ blank_kept(credentials),
      gettext("PayPal settings saved")
    )
  end

  defp gated_event("toggle_razorpay", _params, socket) do
    new_enabled = !socket.assigns.razorpay_enabled
    Settings.update_setting("billing_razorpay_enabled", to_string(new_enabled))

    {:noreply,
     socket
     |> assign(:razorpay_enabled, new_enabled)
     |> assign(:available_providers, Providers.list_available_providers())
     |> put_flash(
       :info,
       if(new_enabled, do: gettext("Razorpay enabled"), else: gettext("Razorpay disabled"))
     )}
  end

  defp gated_event("save_razorpay", params, socket) do
    credentials = [
      {"billing_razorpay_key_id", params["key_id"]},
      {"billing_razorpay_key_secret", params["key_secret"]},
      {"billing_razorpay_webhook_secret", params["webhook_secret"]}
    ]

    save_provider_settings(socket, blank_kept(credentials), gettext("Razorpay settings saved"))
  end

  defp gated_event("toggle_everypay", _params, socket) do
    new_enabled = !socket.assigns.everypay_enabled
    Settings.update_setting("billing_everypay_enabled", to_string(new_enabled))

    {:noreply,
     socket
     |> assign(:everypay_enabled, new_enabled)
     |> assign(:available_providers, Providers.list_available_providers())
     |> put_flash(
       :info,
       if(new_enabled, do: gettext("EveryPay enabled"), else: gettext("EveryPay disabled"))
     )}
  end

  defp gated_event("save_everypay", params, socket) do
    credentials = [
      {"billing_everypay_api_username", params["api_username"]},
      {"billing_everypay_api_secret", params["api_secret"]},
      {"billing_everypay_account_name", params["account_name"]}
    ]

    always = [
      {"billing_everypay_mode", params["mode"] || "test"}
    ]

    case account_currency(params["account_currency"], socket.assigns.everypay_account_currency) do
      :invalid ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("The account currency is a three-letter code (EUR), or blank when unknown.")
         )}

      :not_a_site_currency ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "The account currency must be one of the site's currencies (Billing → Currencies), or Unknown."
           )
         )}

      currency ->
        # A blank one is no setting at all (a setting row refuses a blank value):
        # "unknown", which refuses nothing.
        if currency == nil, do: Settings.delete_setting("billing_everypay_account_currency")

        currency_setting =
          if currency, do: [{"billing_everypay_account_currency", currency}], else: []

        save_provider_settings(
          socket,
          always ++ currency_setting ++ blank_kept(credentials),
          gettext("EveryPay settings saved")
        )
    end
  end

  # A blank field keeps what is stored (below), so this is how a credential leaves the
  # database: offboarding a provider, or a leaked key. The provider is switched off
  # first, so nothing tries to use it half-cleared. Keys are not revoked at the provider.
  defp gated_event("clear_credentials", %{"provider" => provider}, socket) do
    case Map.fetch(@credential_keys, provider) do
      {:ok, keys} ->
        disabled? =
          match?({:ok, _}, Settings.update_setting("billing_#{provider}_enabled", "false"))

        # A key that was never stored is already gone.
        deleted? =
          Enum.all?(keys, fn key ->
            match?({:ok, _}, Settings.delete_setting(key)) or
              Settings.get_setting(key, "") == ""
          end)

        socket = load_provider_settings(socket)

        if disabled? and deleted? do
          {:noreply,
           put_flash(socket, :info, gettext("Credentials deleted and the provider switched off"))}
        else
          {:noreply, put_flash(socket, :error, gettext("Some settings could not be saved"))}
        end

      :error ->
        {:noreply, socket}
    end
  end

  # The credential inputs never carry the stored value (it is a secret), so a
  # field the admin left blank means "keep what is stored", not "clear it".
  defp blank_kept(credentials) do
    Enum.flat_map(credentials, fn {key, value} ->
      case value && String.trim(value) do
        nil -> []
        "" -> []
        trimmed -> [{key, trimmed}]
      end
    end)
  end

  defp save_provider_settings(socket, settings, success_message) do
    failed =
      Enum.reject(settings, fn {key, value} ->
        match?({:ok, _}, Settings.update_setting(key, value))
      end)

    socket = load_provider_settings(socket)

    if failed == [] do
      {:noreply, put_flash(socket, :info, success_message)}
    else
      {:noreply, put_flash(socket, :error, gettext("Some settings could not be saved"))}
    end
  end

  # A code no site currency has would refuse EveryPay for every invoice, so only the
  # site's currencies (and the one already stored) are taken.
  defp account_currency(value, stored) do
    code = (value || "") |> String.trim() |> String.upcase()

    cond do
      code == "" -> nil
      not Regex.match?(~r/^[A-Z]{3}$/, code) -> :invalid
      code == stored or code in site_currency_codes() -> code
      true -> :not_a_site_currency
    end
  end

  # The menu offers the site's currencies; a stored code that is not one of them
  # stays listed so the form does not change it behind the admin's back.
  defp assign_everypay_currency(socket, stored) do
    options = Enum.uniq(site_currency_codes() ++ if(stored in [nil, ""], do: [], else: [stored]))

    socket
    |> assign(:everypay_account_currency, stored || "")
    |> assign(:everypay_currency_options, options)
  end

  defp site_currency_codes do
    Billing.list_currencies() |> Enum.map(& &1.code)
  end
end
