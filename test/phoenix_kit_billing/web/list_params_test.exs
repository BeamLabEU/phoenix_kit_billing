defmodule PhoenixKitBilling.Web.ListParamsTest do
  use ExUnit.Case, async: true

  alias PhoenixKitBilling.Web.ListParams

  describe "page/1" do
    test "reads a page number" do
      assert ListParams.page("3") == 3
      assert ListParams.page(3) == 3
    end

    test "falls back to the first page" do
      for value <- [nil, "", "abc", "0", "-4", -4, ["2"], %{"a" => "2"}] do
        assert ListParams.page(value) == 1, "for #{inspect(value)}"
      end
    end

    # Postgres takes OFFSET as a bigint; the widest page is 100 rows.
    test "keeps the offset of a huge page within a bigint" do
      page = ListParams.page("999999999999999999999999999999")

      assert page > 1_000_000
      assert (page - 1) * 100 < 9_223_372_036_854_775_807
    end
  end

  describe "text/2" do
    test "takes what the database takes" do
      assert ListParams.text("paid") == "paid"
      assert ListParams.text("Ågren %") == "Ågren %"
    end

    test "falls back on anything else" do
      for value <- [nil, ["paid"], %{"a" => "b"}, 3, "a" <> <<0>> <> "b", <<255>>] do
        assert ListParams.text(value) == "", "for #{inspect(value)}"
        assert ListParams.text(value, "all") == "all", "for #{inspect(value)}"
      end
    end
  end

  describe "per_page/2" do
    test "reads a number, kept between 10 and 100" do
      assert ListParams.per_page("50", 25) == 50
      assert ListParams.per_page(50, 25) == 50
      assert ListParams.per_page("5", 25) == 10
      assert ListParams.per_page("-5", 25) == 10
      assert ListParams.per_page("1000", 25) == 100
      assert ListParams.per_page("999999999999999999999999999999", 25) == 100
    end

    test "falls back to the list's default" do
      for value <- [nil, "", "abc", ["50"], %{"a" => "50"}] do
        assert ListParams.per_page(value, 25) == 25, "for #{inspect(value)}"
      end
    end
  end
end

defmodule PhoenixKitBilling.Web.ListAddressTest do
  @moduledoc """
  The admin lists opened with `?page=` and `?per_page=` that are no numbers, as a
  hand-edited or crawled address has them.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  @huge "999999999999999999999999999999"

  @queries [
    "page=&per_page=",
    "page=abc&per_page=abc",
    "page=-2&per_page=-2",
    "page=#{@huge}&per_page=#{@huge}",
    "page[]=2&per_page[]=50"
  ]

  for {list, empty} <- [
        {"invoices", "No invoices found"},
        {"orders", "No orders found"},
        {"transactions", "No transactions found"},
        {"profiles", "No billing profiles found"}
      ],
      query <- @queries do
    test "#{list} opens with ?#{query}", %{conn: conn} do
      path = "/en/admin/billing/#{unquote(list)}?#{unquote(query)}"

      assert {:ok, _view, html} = live(conn, path)
      assert html =~ unquote(empty)
    end
  end
end
