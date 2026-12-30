defmodule PhoenixKitBilling.Web.CurrencySelect do
  @moduledoc """
  The options of a form's currency select.

  A select whose options lack the value it holds shows the first option, and
  saving stores that one. So a record's own currency is always among the options,
  and a form with no listed value asks for one.
  """

  use Gettext, backend: PhoenixKitBilling.Gettext

  @type option :: {String.t(), String.t()}

  @doc "`options` with `kept` added at the end, unless its code is already listed."
  @spec keep([option()], option() | nil) :: [option()]
  def keep(options, nil), do: options

  def keep(options, {_label, code} = kept) do
    if unlisted?(options, code), do: options ++ [kept], else: options
  end

  @doc "Whether no option has `value`, which is when the form has to ask for one."
  @spec unlisted?([option()], term()) :: boolean()
  def unlisted?(options, value), do: not Enum.any?(options, fn {_, code} -> code == value end)

  @doc "The empty option to show while `value` is not among `options`, else `nil`."
  @spec prompt([option()], term()) :: String.t() | nil
  def prompt(options, value) do
    if unlisted?(options, value), do: gettext("Select a currency...")
  end
end
