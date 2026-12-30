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

  describe "with no base currency" do
    defp clear_base_currency do
      import Ecto.Query

      PhoenixKitBilling.Currency
      |> where([c], c.is_default)
      |> PhoenixKit.RepoHelper.repo().update_all(set: [is_default: false])

      PhoenixKit.Cache.clear(:billing_currencies)
    end

    defp asks?(view), do: has_element?(view, "#{@select}[required] option[value='']")

    defp new_view(conn) do
      clear_base_currency()
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/new")
      view
    end

    @fields %{"name" => "New", "slug" => "new-plan", "price" => "5"}

    test "a new type keeps asking for one while the form is filled in", %{conn: conn} do
      view = new_view(conn)
      assert asks?(view)

      view |> form(@form, %{"subscription_type" => @fields}) |> render_change()

      assert asks?(view)
      refute selected?(view, "EUR")
    end

    test "a new type is not created without one", %{conn: conn} do
      view = new_view(conn)

      view |> form(@form, %{"subscription_type" => @fields}) |> render_change()
      view |> form(@form, %{"subscription_type" => @fields}) |> render_submit()

      assert Billing.list_subscription_types() == []
      assert has_element?(view, "#flash-error", "Select a currency...")
      assert asks?(view)
    end

    test "a new type takes the one picked", %{conn: conn} do
      view = new_view(conn)

      view
      |> form(@form, %{"subscription_type" => Map.put(@fields, "currency", "USD")})
      |> render_submit()

      assert [%{currency: "USD"}] = Billing.list_subscription_types()
    end
  end

  test "an empty currency leaves the stored one", %{conn: conn} do
    type = type_in("USD")
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")

    render_hook(view, "save", %{
      "subscription_type" => %{"name" => "Renamed", "price" => "10.00", "currency" => ""}
    })

    assert {:ok, %{name: "Renamed", currency: "USD"}} =
             Billing.get_subscription_type(type.uuid)
  end

  test "a currency that is not a text is refused", %{conn: conn} do
    type = type_in("USD")
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")

    render_hook(view, "save", %{
      "subscription_type" => %{"name" => "Renamed", "price" => "10.00", "currency" => ["EUR"]}
    })

    assert {:ok, %{currency: "USD"}} = Billing.get_subscription_type(type.uuid)
  end

  test "an empty currency leaves a new type in the base one", %{conn: conn} do
    make_base("SEK")
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/new")

    render_hook(view, "save", %{
      "subscription_type" => %{"name" => "New", "slug" => "nn", "price" => "5", "currency" => ""}
    })

    assert [%{currency: "SEK"}] = Billing.list_subscription_types()
  end

  test "a currency the form does not offer is not saved", %{conn: conn} do
    type = type_in("USD")
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")

    render_hook(view, "save", %{
      "subscription_type" => %{"name" => "Renamed", "price" => "10.00", "currency" => "XTS"}
    })

    assert {:ok, %{currency: "USD", name: name}} = Billing.get_subscription_type(type.uuid)
    assert name != "Renamed"
    assert has_element?(view, "label.select-error")
  end

  test "a new type is not created in a currency the form does not offer", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/new")

    render_hook(view, "save", %{
      "subscription_type" => %{
        "name" => "New",
        "slug" => "nn",
        "price" => "5",
        "currency" => "XTS"
      }
    })

    assert Billing.list_subscription_types() == []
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
