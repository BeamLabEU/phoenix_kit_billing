defmodule PhoenixKitBilling.Providers do
  @moduledoc """
  Provider registry and helper functions for payment providers.

  This module serves as the central point for working with payment providers.
  It handles provider lookup, availability checking, and configuration.

  ## Available Providers

  - `:stripe` - Stripe payments (cards, wallets)
  - `:paypal` - PayPal payments
  - `:razorpay` - Razorpay payments (India)
  - `:everypay` - EveryPay payments (Baltics)

  ## Usage

      # Get a provider module
      provider = Providers.get_provider(:stripe)
      provider.create_checkout_session(invoice, opts)

      # List available providers
      Providers.list_available_providers()
      #=> [:stripe, :paypal]

      # Check if provider is available
      Providers.provider_enabled?(:stripe)
      #=> true
  """

  alias PhoenixKit.Settings
  alias PhoenixKitBilling.Providers.Provider
  alias PhoenixKitBilling.Providers.Types.ProviderInfo

  @providers %{
    stripe: PhoenixKitBilling.Providers.Stripe,
    paypal: PhoenixKitBilling.Providers.PayPal,
    razorpay: PhoenixKitBilling.Providers.Razorpay,
    everypay: PhoenixKitBilling.Providers.EveryPay
  }

  @provider_names Map.keys(@providers)

  @doc """
  Returns the provider module for the given provider name.

  ## Parameters

  - `name` - Provider name as atom or string

  ## Returns

  - Provider module if found
  - `nil` if provider not found

  ## Examples

      iex> Providers.get_provider(:stripe)
      PhoenixKitBilling.Providers.Stripe

      iex> Providers.get_provider("paypal")
      PhoenixKitBilling.Providers.PayPal

      iex> Providers.get_provider(:unknown)
      nil
  """
  @spec get_provider(atom() | String.t()) :: module() | nil
  def get_provider(name) when is_atom(name), do: @providers[name]
  def get_provider(name) when is_binary(name), do: @providers[String.to_existing_atom(name)]

  @doc """
  Returns a list of all provider names.

  ## Examples

      Providers.all_providers()
      #=> [:stripe, :paypal, :razorpay, :everypay]
  """
  @spec all_providers() :: [atom()]
  def all_providers, do: @provider_names

  @doc """
  Returns a list of available (enabled and configured) provider names.

  Checks each provider's `available?/0` callback to determine availability.

  ## Examples

      iex> Providers.list_available_providers()
      [:stripe, :paypal]
  """
  @spec list_available_providers() :: [atom()]
  def list_available_providers do
    @providers
    |> Enum.filter(fn {_name, module} ->
      Code.ensure_loaded?(module) && function_exported?(module, :available?, 0) &&
        module.available?()
    end)
    |> Enum.map(fn {name, _module} -> name end)
  end

  @doc """
  Checks if a provider is enabled and available.

  ## Parameters

  - `name` - Provider name as atom or string

  ## Returns

  - `true` if provider is available
  - `false` if provider is not available or not found

  ## Examples

      iex> Providers.provider_enabled?(:stripe)
      true

      iex> Providers.provider_enabled?(:unknown)
      false
  """
  @spec provider_enabled?(atom() | String.t()) :: boolean()
  def provider_enabled?(name) do
    case get_provider(name) do
      nil -> false
      module -> Code.ensure_loaded?(module) && module.available?()
    end
  end

  @doc """
  Checks if a provider exists (regardless of availability).

  ## Examples

      iex> Providers.provider_exists?(:stripe)
      true

      iex> Providers.provider_exists?(:bitcoin)
      false
  """
  @spec provider_exists?(atom() | String.t()) :: boolean()
  def provider_exists?(name) when is_atom(name), do: Map.has_key?(@providers, name)

  def provider_exists?(name) when is_binary(name) do
    provider_exists?(String.to_existing_atom(name))
  rescue
    ArgumentError -> false
  end

  @doc """
  Gets the setting key for a provider's enabled status.

  ## Examples

      iex> Providers.enabled_setting_key(:stripe)
      "billing_stripe_enabled"
  """
  @spec enabled_setting_key(atom()) :: String.t()
  def enabled_setting_key(provider) do
    "billing_#{provider}_enabled"
  end

  @doc """
  Checks if a provider is enabled in settings.

  This is a lower-level check that only looks at the setting,
  not whether the provider is fully configured.

  ## Examples

      iex> Providers.setting_enabled?(:stripe)
      true
  """
  @spec setting_enabled?(atom()) :: boolean()
  def setting_enabled?(provider) do
    Settings.get_setting(enabled_setting_key(provider), "false") == "true"
  end

  @doc """
  Creates a checkout session using the specified provider.

  Convenience function that looks up the provider and calls
  `create_checkout_session/2`.

  ## Parameters

  - `provider` - Provider name
  - `invoice` - Invoice to pay
  - `opts` - Options passed to provider

  ## Returns

  - `{:ok, checkout_session}` - Session created
  - `{:error, :provider_not_found}` - Provider doesn't exist
  - `{:error, :provider_not_available}` - Provider not configured
  - `{:error, reason}` - Provider-specific error
  """
  @spec create_checkout_session(atom() | String.t(), map(), keyword()) ::
          {:ok, Provider.checkout_session()} | {:error, term()}
  def create_checkout_session(provider, invoice, opts \\ []) do
    with {:ok, module} <- get_available_provider(provider),
         true <- hosted_checkout?(provider) || {:error, :not_supported} do
      module.create_checkout_session(invoice, opts)
    end
  end

  # PayPal's hosted checkout is not finished: an approved order is never captured,
  # and its webhooks are not verified (they need the whole header map). Until it is,
  # it is not offered; its saved-method charges are a separate path and stay.
  @no_hosted_checkout ~w(paypal)

  @doc """
  Whether `provider` offers hosted checkout (`create_checkout_session/3`). PayPal
  does not yet.
  """
  @spec hosted_checkout?(atom() | String.t()) :: boolean()
  def hosted_checkout?(provider), do: to_string(provider) not in @no_hosted_checkout

  @doc """
  Whether `provider` can take a payment in `currency`. Only EveryPay can say no
  (its processing account fixes the currency: `billing_everypay_account_currency`);
  every other provider charges in the currency it is given.
  """
  @spec supports_currency?(atom() | String.t(), String.t() | nil) :: boolean()
  def supports_currency?(provider, currency) do
    case get_provider(provider) do
      nil ->
        false

      module ->
        if Code.ensure_loaded?(module) and function_exported?(module, :supports_currency?, 1),
          do: module.supports_currency?(currency),
          else: true
    end
  end

  @doc """
  The checkout providers that can take a payment of `invoice`: the pay buttons its
  page shows.
  """
  @spec list_checkout_providers_for(map()) :: [atom()]
  def list_checkout_providers_for(%{currency: currency}) do
    Enum.filter(list_checkout_providers(), &supports_currency?(&1, currency))
  end

  @doc """
  The available providers that offer hosted checkout: the pay buttons an invoice
  page shows.
  """
  @spec list_checkout_providers() :: [atom()]
  def list_checkout_providers do
    Enum.filter(list_available_providers(), &hosted_checkout?/1)
  end

  @doc """
  Creates a setup session using the specified provider.

  ## Parameters

  - `provider` - Provider name
  - `user` - User to save payment method for
  - `opts` - Options passed to provider

  ## Returns

  - `{:ok, setup_session}` - Session created
  - `{:error, reason}` - Failed
  """
  @spec create_setup_session(atom() | String.t(), map(), keyword()) ::
          {:ok, Provider.setup_session()} | {:error, term()}
  def create_setup_session(provider, user, opts \\ []) do
    with {:ok, module} <- get_available_provider(provider) do
      module.create_setup_session(user, opts)
    end
  end

  @doc """
  Charges a saved payment method using the appropriate provider.

  ## Parameters

  - `payment_method` - Saved payment method record (must include :provider)
  - `amount` - Amount to charge
  - `opts` - Options passed to provider

  ## Returns

  - `{:ok, charge_result}` - Charge successful
  - `{:error, reason}` - Charge failed
  """
  @spec charge_payment_method(map(), Decimal.t(), keyword()) ::
          {:ok, Provider.charge_result()} | {:error, term()}
  def charge_payment_method(%{provider: provider} = payment_method, amount, opts \\ []) do
    with {:ok, module} <- get_available_provider(provider) do
      module.charge_payment_method(payment_method, amount, opts)
    end
  end

  @doc """
  Verifies a webhook signature for the specified provider.

  ## Parameters

  - `provider` - Provider name
  - `payload` - Raw request body
  - `signature` - Signature from headers
  - `secret` - Webhook secret

  ## Returns

  - `:ok` - Signature valid
  - `{:error, :invalid_signature}` - Signature invalid
  - `{:error, :provider_not_found}` - Provider doesn't exist
  """
  @spec verify_webhook_signature(atom() | String.t(), binary(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def verify_webhook_signature(provider, payload, signature, secret) do
    case get_provider(provider) do
      nil -> {:error, :provider_not_found}
      module -> module.verify_webhook_signature(payload, signature, secret)
    end
  end

  @doc """
  Handles a webhook event for the specified provider.

  ## Parameters

  - `provider` - Provider name
  - `payload` - Decoded JSON payload

  ## Returns

  - `{:ok, webhook_event}` - Event parsed
  - `{:error, reason}` - Failed to parse
  """
  @spec handle_webhook_event(atom() | String.t(), map()) ::
          {:ok, Provider.webhook_event()} | {:error, term()}
  def handle_webhook_event(provider, payload) do
    case get_provider(provider) do
      nil -> {:error, :provider_not_found}
      module -> module.handle_webhook_event(payload)
    end
  end

  @doc """
  Creates a refund using the appropriate provider.

  ## Parameters

  - `provider` - Provider name
  - `provider_transaction_id` - Provider's transaction ID
  - `amount` - Amount to refund (nil for full refund)
  - `opts` - Options

  ## Returns

  - `{:ok, refund_result}` - Refund created
  - `{:error, reason}` - Refund failed
  """
  @spec create_refund(atom() | String.t(), String.t(), Decimal.t() | nil, keyword()) ::
          {:ok, Provider.refund_result()} | {:error, term()}
  def create_refund(provider, provider_transaction_id, amount, opts \\ []) do
    with {:ok, module} <- get_available_provider(provider) do
      module.create_refund(provider_transaction_id, amount, opts)
    end
  end

  @doc """
  The provider's running total of refunds on a payment (`refunded_total/1`):
  `{:ok, %{amount_refunded_total: minor_units, currency: code}}`,
  `{:error, :not_supported}` for a provider without one, or another error.
  """
  @spec refunded_total(atom() | String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def refunded_total(provider, payment_id, assumed_currency \\ nil)
      when is_binary(payment_id) do
    with {:ok, module} <- get_available_provider(provider) do
      cond do
        assumed_currency && function_exported?(module, :refunded_total, 2) ->
          module.refunded_total(payment_id, assumed_currency)

        function_exported?(module, :refunded_total, 1) ->
          module.refunded_total(payment_id)

        true ->
          {:error, :not_supported}
      end
    end
  end

  @doc """
  Whether the refund sent under `idempotency_key` was made (`refund_made?/2`):
  `{:error, :not_supported}` for a provider that cannot say.
  """
  @spec refund_made?(atom() | String.t(), String.t(), String.t()) ::
          {:ok, boolean()} | {:error, term()}
  def refund_made?(provider, payment_id, idempotency_key) do
    with {:ok, module} <- get_available_provider(provider) do
      if function_exported?(module, :refund_made?, 2),
        do: module.refund_made?(payment_id, idempotency_key),
        else: {:error, :not_supported}
    end
  end

  @doc """
  Whether `expire_checkout_session/2` can close `provider`'s hosted checkout
  sessions now: the provider is available (enabled and configured) and
  implements the optional `expire_checkout_session/1`.
  """
  @spec closes_checkout?(atom() | String.t()) :: boolean()
  def closes_checkout?(provider) when is_atom(provider) or is_binary(provider) do
    with true <- provider_exists?(provider),
         {:ok, module} <- get_available_provider(provider) do
      function_exported?(module, :expire_checkout_session, 1)
    else
      _ -> false
    end
  end

  def closes_checkout?(_), do: false

  @doc """
  `closes_checkout?/1` for one session: a provider may hold sessions that nothing
  closes (`closable_checkout_session?/1`).
  """
  @spec closes_checkout?(atom() | String.t(), String.t()) :: boolean()
  def closes_checkout?(provider, session_id) when is_binary(session_id),
    do: closes_checkout?(provider) and not never_closes?(provider, session_id)

  @doc """
  Closes a hosted checkout session at its provider, so it can no longer be paid.

  Returns `:ok`, `{:error, :checkout_completed}` when the customer already paid
  through the session, `{:error, :not_supported}` when the provider cannot close
  its sessions (`expire_checkout_session/1` is optional; configured or not), or another
  `{:error, reason}`. A provider that could but is not configured answers
  `{:error, :provider_not_available}`.
  """
  @spec expire_checkout_session(atom() | String.t(), String.t()) :: :ok | {:error, term()}
  def expire_checkout_session(provider, session_id) when is_binary(session_id) do
    if never_closes?(provider, session_id) do
      {:error, :not_supported}
    else
      with {:ok, module} <- get_available_provider(provider),
           do: module.expire_checkout_session(session_id)
    end
  end

  # A known provider without the optional callback, or a session of one that nothing
  # closes: there is nothing to ask it.
  defp never_closes?(provider, session_id) do
    provider_exists?(provider) and
      not closable?(Code.ensure_loaded!(get_provider(provider)), session_id)
  end

  defp closable?(module, session_id) do
    function_exported?(module, :expire_checkout_session, 1) and
      (not function_exported?(module, :closable_checkout_session?, 1) or
         module.closable_checkout_session?(session_id))
  end

  @doc """
  Returns display information for a provider.

  ## Examples

      iex> Providers.provider_info(:stripe)
      %{name: "Stripe", icon: "stripe", color: "#635BFF"}
  """
  @spec provider_info(atom()) :: ProviderInfo.t()
  def provider_info(:stripe) do
    %ProviderInfo{
      name: "Stripe",
      icon: "stripe",
      color: "#635BFF",
      description: "Accept cards, wallets, and more"
    }
  end

  def provider_info(:paypal) do
    %ProviderInfo{
      name: "PayPal",
      icon: "paypal",
      color: "#003087",
      description: "PayPal and credit/debit cards"
    }
  end

  def provider_info(:razorpay) do
    %ProviderInfo{
      name: "Razorpay",
      icon: "razorpay",
      color: "#072654",
      description: "Popular payment gateway in India"
    }
  end

  def provider_info(:everypay) do
    %ProviderInfo{
      name: "EveryPay",
      icon: "credit-card",
      color: "#0044CC",
      description: "Card payments via the EveryPay gateway (Baltics)"
    }
  end

  def provider_info(_) do
    %ProviderInfo{name: "Unknown", icon: "credit-card", color: "#6B7280"}
  end

  # Private helpers

  defp get_available_provider(provider) do
    case get_provider(provider) do
      nil ->
        {:error, :provider_not_found}

      module ->
        if Code.ensure_loaded?(module) && function_exported?(module, :available?, 0) &&
             module.available?() do
          {:ok, module}
        else
          {:error, :provider_not_available}
        end
    end
  end
end
