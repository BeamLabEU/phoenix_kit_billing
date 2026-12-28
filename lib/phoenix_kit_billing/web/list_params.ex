defmodule PhoenixKitBilling.Web.ListParams do
  @moduledoc """
  `?page=` and `?per_page=` of the admin lists. They come from the address bar, so
  they can be anything, and none of it may raise.
  """

  alias PhoenixKit.Utils.Pagination

  # Far past any real list, while `(page - 1) * per_page` still fits the bigint an
  # OFFSET takes. Core's parser has no upper bound.
  @max_page 1_000_000_000

  @per_page_range 10..100

  @doc "The page number of a `?page` param: a positive integer, 1 when it is none."
  @spec page(term()) :: pos_integer()
  def page(value), do: value |> Pagination.parse_page() |> min(@max_page)

  @doc "The page size of a `?per_page` param, kept in 10..100; `default` when it is none."
  @spec per_page(term(), pos_integer()) :: pos_integer()
  def per_page(value, _default) when is_integer(value), do: clamp(value)

  def per_page(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {number, _rest} -> clamp(number)
      :error -> default
    end
  end

  def per_page(_value, default), do: default

  defp clamp(number), do: number |> max(@per_page_range.first) |> min(@per_page_range.last)
end
