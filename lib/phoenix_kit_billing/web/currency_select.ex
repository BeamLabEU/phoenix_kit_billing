defmodule PhoenixKitBilling.Web.CurrencySelect do
  @moduledoc """
  A form's currency select: the record's own currency is always among the options
  (`PhoenixKitBilling.Web.SelectOptions`), and a form with no listed value asks
  for one.
  """

  use Gettext, backend: PhoenixKitBilling.Gettext

  alias PhoenixKitBilling.Web.SelectOptions

  defdelegate keep(options, kept), to: SelectOptions
  defdelegate unlisted?(options, value), to: SelectOptions

  @doc "The empty option to show while `value` is not among `options`, else `nil`."
  @spec prompt([SelectOptions.option()], term()) :: String.t() | nil
  def prompt(options, value) do
    if unlisted?(options, value), do: gettext("Select a currency...")
  end
end
