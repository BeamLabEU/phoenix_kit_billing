defmodule PhoenixKitBilling.Web.SelectOptions do
  @moduledoc """
  The options of a form's select around a stored value.

  A select whose options lack the value it holds shows the first option, and
  saving stores that one. So a record's own value is always among the options.
  """

  @type option :: {String.t(), String.t()}

  @doc "`options` with `kept` added at the end, unless its value is already listed."
  @spec keep([option()], option() | nil) :: [option()]
  def keep(options, nil), do: options

  def keep(options, {_label, value} = kept) do
    if unlisted?(options, value), do: options ++ [kept], else: options
  end

  @doc "Whether no option has `value`."
  @spec unlisted?([option()], term()) :: boolean()
  def unlisted?(options, value), do: not Enum.any?(options, fn {_, listed} -> listed == value end)
end
