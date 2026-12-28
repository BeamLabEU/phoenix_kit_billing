defmodule PhoenixKitBilling.TaxRate do
  @moduledoc false
  # The `billing_default_tax_rate` setting, read one way by everything that taxes. It
  # holds a percentage: "24" is 24%.

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Number

  @key "billing_default_tax_rate"

  @doc """
  A percentage as typed into the settings form: 0 to 100, with a dot or a comma.
  Blank is `{:error, :empty}`.
  """
  def parse(text), do: Number.parse_decimal(text, min: 0, max: 100)

  @doc """
  The percentage a stored value means, or `:error`. Blank is zero, and a percent sign
  after the number is read past.
  """
  def parse_stored(value) do
    case value |> to_string() |> String.trim() do
      "" ->
        {:ok, Decimal.new(0)}

      text ->
        case text |> String.replace_suffix("%", "") |> parse() do
          {:ok, percent} -> {:ok, percent}
          {:error, _reason} -> :error
        end
    end
  end

  @doc "The setting as stored."
  def stored, do: Settings.get_setting_cached(@key, "0")

  @doc """
  The default rate as a fraction, zero while tax is off; `:error` when tax is on and
  the stored value cannot be read.
  """
  def configured do
    if PhoenixKitBilling.tax_enabled?() do
      with {:ok, percent} <- parse_stored(stored()), do: {:ok, Decimal.div(percent, 100)}
    else
      {:ok, Decimal.new(0)}
    end
  end
end
