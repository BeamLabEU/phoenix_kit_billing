defmodule PhoenixKitBilling.Web.SubscriptionTypeCurrencyTest do
  @moduledoc """
  The currency select of the subscription type form. A select whose options lack
  the value it holds shows the first option, and saving stores that one.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  @form "form[phx-submit='save']"
  @select "select[name='subscription_type[currency]']"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    PhoenixKit.Cache.clear(:billing_currencies)
    on_exit(fn -> PhoenixKit.Cache.clear(:billing_currencies) end)

    %{conn: put_test_scope(conn, fake_scope())}
  end

  defp type_in(currency) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        "name" => "Plan",
        "slug" => "plan-#{System.unique_integer([:positive])}",
        "price" => "10.00",
        "currency" => currency
      })

    type
  end

  defp make_base(code) do
    {:ok, currency} =
      Billing.create_currency(%{code: code, name: "Currency #{code}", symbol: code})

    {:ok, _} = Billing.set_default_currency(currency)
  end

  defp selected?(view, code),
    do: has_element?(view, "#{@select} option[value='#{code}'][selected]")

  test "keeps a stored currency that the list does not have", %{conn: conn} do
    type = type_in("SEK")

    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")
    view |> form(@form, %{"subscription_type" => %{"name" => "Renamed"}}) |> render_submit()

    assert {:ok, stored} = Billing.get_subscription_type(type.uuid)
    assert stored.name == "Renamed"
    assert stored.currency == "SEK"
  end

  test "keeps offering the stored currency after another one is picked", %{conn: conn} do
    type = type_in("SEK")

    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")
    view |> form(@form, %{"subscription_type" => %{"currency" => "USD"}}) |> render_change()

    assert has_element?(view, "#{@select} option[value='SEK']")
    assert selected?(view, "USD")
  end

  test "lists a stored currency the list has once", %{conn: conn} do
    type = type_in("USD")

    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")

    values =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#{@select} option")
      |> LazyHTML.attribute("value")

    assert values == ~w(EUR USD GBP INR)
  end

  test "a new type starts in a base currency the list does not have", %{conn: conn} do
    make_base("SEK")

    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/new")

    assert selected?(view, "SEK")

    view
    |> form(@form, %{
      "subscription_type" => %{"name" => "New", "slug" => "new-plan", "price" => "5"}
    })
    |> render_submit()

    assert [%{currency: "SEK"}] = Billing.list_subscription_types()
  end
end
