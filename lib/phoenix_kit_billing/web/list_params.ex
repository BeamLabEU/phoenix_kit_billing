defmodule PhoenixKitBilling.Web.ListParams do
  @moduledoc """
  The params of the admin lists. They come from the address bar, so they can be
  anything, and none of it may raise.
  """

  alias PhoenixKit.Utils.Pagination

  # Far past any real list, while `(page - 1) * per_page` still fits the bigint an
  # OFFSET takes. Core's parser has no upper bound.
  @max_page 1_000_000_000

  @per_page_range 10..100

  @doc """
  A search or filter param: text the database takes, else `default`. A map or a list
  is what `?status[]=x` gives, and Postgres refuses a zero byte.
  """
  @spec text(term(), String.t()) :: String.t()
  def text(value, default \\ "")

  def text(value, default) when is_binary(value) do
    if String.contains?(value, <<0>>), do: default, else: value
  end

  def text(_value, default), do: default

  @doc """
  The params of a filter event, without those that are no text or whole number, so
  that `URI.encode_query/1` takes what is left.
  """
  @spec event_params(map()) :: map()
  def event_params(params),
    do: Map.filter(params, fn {_key, value} -> is_binary(value) or is_integer(value) end)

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

  @doc "The last page `total_count` rows make, at least 1."
  @spec last_page(non_neg_integer(), pos_integer()) :: pos_integer()
  def last_page(total_count, per_page), do: max(1, ceil(total_count / per_page))

  defp clamp(number), do: number |> max(@per_page_range.first) |> min(@per_page_range.last)
end
