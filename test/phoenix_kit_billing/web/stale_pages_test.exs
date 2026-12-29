defmodule PhoenixKitBilling.Web.StalePagesTest do
  @moduledoc """
  An action on a page that has fallen behind: what it was asked of was changed or
  deleted meanwhile. The page says so, shows what is stored (or goes to the list when
  the record is gone) and does not crash.
  """

  use PhoenixKitBilling.LiveCase, async: false

  import Ecto.Query, only: [where: 3]

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Currency, Invoice, Subscription, SubscriptionType}
  alias PhoenixKitBilling.Test.Repo

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email)), user: user}
  end

  defp type! do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Stale plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR",
        trial_days: 14
      })

    type
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, "/en/admin/billing" <> path)
    view
  end

  describe "the types list, for a type deleted meanwhile" do
    for {name, event} <- [
          {"Delete", "delete_subscription_type"},
          {"Deactivate", "toggle_active"},
          {"Apply price", "apply_plan_price"}
        ] do
      test "#{name} says it is gone and drops the row", %{conn: conn} do
        type = type!()
        view = open(conn, "/subscription-types")
        assert render(view) =~ type.name
        Repo.delete!(type)

        html = render_hook(view, unquote(event), %{"uuid" => type.uuid})

        assert html =~ "Subscription type not found"
        refute has_element?(view, ~s([phx-value-uuid="#{type.uuid}"]))
      end
    end
  end

  test "saving a type deleted meanwhile goes to the list", %{conn: conn} do
    type = type!()
    view = open(conn, "/subscription-types/#{type.uuid}/edit")
    Repo.delete!(type)

    render_hook(view, "save", %{"subscription_type" => %{"name" => "Renamed"}})

    assert_redirect(view, "/admin/billing/subscription-types")
    refute Repo.get(SubscriptionType, type.uuid)
  end

  describe "pause and resume" do
    setup %{user: user} do
      {:ok, subscription} =
        Billing.create_subscription(user.uuid, %{subscription_type_uuid: type!().uuid})

      %{subscription: Repo.get!(Subscription, subscription.uuid)}
    end

    for {page, path, event} <- [
          {"the subscription page", "", "pause"},
          {"the subscription page", "", "resume"},
          {"the edit page", "/edit", "pause_subscription"},
          {"the edit page", "/edit", "resume_subscription"}
        ] do
      test "#{event} on #{page} goes to the list when it is gone",
           %{conn: conn, subscription: subscription} do
        view = open(conn, "/subscriptions/#{subscription.uuid}" <> unquote(path))
        Repo.delete!(subscription)

        render_hook(view, unquote(event), %{})

        assert_redirect(view, "/admin/billing/subscriptions")
      end
    end

    for {page, path, event} <- [
          {"the subscription page", "", "pause"},
          {"the edit page", "/edit", "pause_subscription"}
        ] do
      test "#{event} on #{page} shows the stored status after a refusal",
           %{conn: conn, subscription: subscription} do
        # A trial has no Pause button.
        subscription |> Ecto.Changeset.change(status: "active") |> Repo.update!()
        view = open(conn, "/subscriptions/#{subscription.uuid}" <> unquote(path))
        assert has_element?(view, ~s([phx-click="#{unquote(event)}"]))

        subscription |> Ecto.Changeset.change(status: "cancelled") |> Repo.update!()
        render_hook(view, unquote(event), %{})

        refute has_element?(view, ~s([phx-click="#{unquote(event)}"]))
        assert Repo.get!(Subscription, subscription.uuid).status == "cancelled"
      end
    end
  end

  test "a receipt generated meanwhile appears on the invoice page",
       %{conn: conn, user: user} do
    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{total: Decimal.new("30.00"), currency: "EUR"})

    {:ok, sent} = invoice |> Invoice.status_changeset("sent") |> Repo.update()
    # Paid in part: the payment that pays in full issues the receipt itself.
    {:ok, _} = Billing.record_payment(sent, %{amount: "10.00", payment_method: "bank"}, nil)

    view = open(conn, "/invoices/#{invoice.uuid}")
    assert has_element?(view, ~s(button[phx-click="generate_receipt"]))
    {:ok, _} = Billing.generate_receipt(Repo.get!(Invoice, invoice.uuid))

    html = render_hook(view, "generate_receipt", %{})

    assert html =~ "A receipt has already been generated."
    refute has_element?(view, ~s(button[phx-click="generate_receipt"]))
  end

  describe "the currencies page, for a currency deleted meanwhile" do
    setup do
      Repo.delete_all(Currency)

      {:ok, _} =
        Billing.create_currency(%{
          code: "EUR",
          name: "Euro",
          symbol: "€",
          is_default: true,
          exchange_rate: "1.0"
        })

      {:ok, currency} =
        Billing.create_currency(%{
          code: "SEK",
          name: "Krona",
          symbol: "kr",
          exchange_rate: "11.0"
        })

      %{currency: currency}
    end

    for event <-
          ~w(toggle_enabled enable_currency disable_currency set_default delete_currency) do
      test "#{event} says it is gone and drops the row", %{conn: conn, currency: currency} do
        view = open(conn, "/currencies")
        Repo.delete!(currency)

        html = render_hook(view, unquote(event), %{"uuid" => currency.uuid})

        assert html =~ "The requested record was not found."
        refute has_element?(view, ~s([phx-value-uuid="#{currency.uuid}"]))
      end
    end

    test "saving its form closes it and drops the row", %{conn: conn, currency: currency} do
      view = open(conn, "/currencies")
      render_hook(view, "show_edit_form", %{"uuid" => currency.uuid})
      Repo.delete!(currency)

      html = render_hook(view, "save", %{"currency" => %{"name" => "Renamed"}})

      assert html =~ "The requested record was not found."
      refute has_element?(view, ~s([phx-value-uuid="#{currency.uuid}"]))
      refute Repo.get(Currency, currency.uuid)
    end

    test "the context answers instead of raising", %{currency: currency} do
      Repo.delete!(currency)

      assert {:error, _} = Billing.update_currency(currency, %{name: "Renamed"})
      assert {:error, _} = Billing.delete_currency(currency)
      assert {:error, :not_found} = Billing.set_default_currency(currency)
    end
  end

  describe "the currency menus" do
    setup do
      PhoenixKit.Cache.clear(:billing_currencies)
      Repo.delete_all(Currency)

      {:ok, base} =
        Billing.create_currency(%{
          code: "USD",
          name: "Dollar",
          symbol: "$",
          is_default: true,
          exchange_rate: "1.0"
        })

      {:ok, other} =
        Billing.create_currency(%{
          code: "SEK",
          name: "Krona",
          symbol: "kr",
          exchange_rate: "11.0"
        })

      %{base: base, other: other}
    end

    # The item of the row's menu (`menu`) or of the card's (`card-menu`), as a person
    # presses it.
    defp press(view, currency, event, menu \\ "menu") do
      view
      |> element(~s(##{menu}-#{currency.uuid}-content button[phx-click="#{event}"]))
      |> render_click()
    end

    for menu <- ["menu", "card-menu"] do
      test "Disable and Enable in the #{menu} do what they say", %{conn: conn, other: other} do
        view = open(conn, "/currencies")

        press(view, other, "disable_currency", unquote(menu))
        refute Repo.reload!(other).enabled

        press(view, other, "enable_currency", unquote(menu))
        assert Repo.reload!(other).enabled
      end
    end

    test "Enable enables when someone else already did", %{conn: conn, other: other} do
      {:ok, disabled} = Billing.update_currency(other, %{enabled: false})
      view = open(conn, "/currencies")
      {:ok, _} = Billing.update_currency(disabled, %{enabled: true})

      press(view, other, "enable_currency")

      assert Repo.reload!(other).enabled
    end

    test "Disable disables when someone else already did", %{conn: conn, other: other} do
      view = open(conn, "/currencies")
      {:ok, _} = Billing.update_currency(other, %{enabled: false})

      press(view, other, "disable_currency")

      refute Repo.reload!(other).enabled
    end

    test "the default currency is not disabled, and the page says so",
         %{conn: conn, base: base} do
      view = open(conn, "/currencies")

      press(view, base, "disable_currency")

      assert has_element?(view, "#flash-error", "The default currency cannot be disabled")
      assert Repo.reload!(base).enabled

      # Its switch cannot be moved: the browser would show it off while it stays on.
      assert has_element?(
               view,
               ~s(input[phx-click="toggle_enabled"][phx-value-uuid="#{base.uuid}"][disabled])
             )
    end

    test "a currency made the default meanwhile is not disabled",
         %{conn: conn, other: other} do
      view = open(conn, "/currencies")
      {:ok, _} = Billing.set_default_currency(other)

      press(view, other, "disable_currency")

      assert has_element?(view, "#flash-error", "The default currency cannot be disabled")
      assert Repo.reload!(other).enabled
    end

    test "a currency made the default meanwhile is not deleted", %{conn: conn, other: other} do
      view = open(conn, "/currencies")
      {:ok, _} = Billing.set_default_currency(other)

      html = press(view, other, "delete_currency")

      assert html =~ "Cannot delete the default currency"
      assert Repo.get(Currency, other.uuid)
    end

    test "the edit form does not disable the default currency", %{conn: conn, base: base} do
      view = open(conn, "/currencies")

      view
      |> element(
        "button:not([role='menuitem'])[phx-click='show_edit_form'][phx-value-uuid='#{base.uuid}']"
      )
      |> render_click()

      html = view |> form("#currency-form", currency: %{enabled: "false"}) |> render_submit()

      assert html =~ "the default currency cannot be disabled"
      assert Repo.reload!(base).enabled
    end

    test "the edit form opened before it became the default does not disable it",
         %{conn: conn, other: other} do
      view = open(conn, "/currencies")

      view
      |> element(
        "button:not([role='menuitem'])[phx-click='show_edit_form'][phx-value-uuid='#{other.uuid}']"
      )
      |> render_click()

      {:ok, _} = Billing.set_default_currency(other)

      html = view |> form("#currency-form", currency: %{enabled: "false"}) |> render_submit()

      assert html =~ "the default currency cannot be disabled"
      assert Repo.reload!(other).enabled
    end

    test "the context does not disable the default currency", %{base: base} do
      assert {:error, changeset} = Billing.update_currency(base, %{enabled: false})
      assert %{enabled: [_]} = errors_on(changeset)
    end

    test "the context does not disable one that became the default after it was read",
         %{other: other} do
      {:ok, _} = Billing.set_default_currency(other)

      assert {:error, changeset} = Billing.update_currency(other, %{enabled: false})
      assert %{enabled: [_]} = errors_on(changeset)
      assert Repo.reload!(other).enabled
    end

    test "nor delete it", %{other: other} do
      {:ok, _} = Billing.set_default_currency(other)

      assert Billing.delete_currency(other) == {:error, :is_default}
      assert Repo.reload!(other)
    end

    test "a refused Disable says why", %{conn: conn, other: other} do
      {1, _} =
        Currency
        |> where([c], c.uuid == ^other.uuid)
        |> Repo.update_all(set: [rounding_rule: "charm_99", decimal_places: 0])

      view = open(conn, "/currencies")

      assert press(view, other, "disable_currency") =~
               "charm rules need exactly two decimal places"

      assert Repo.reload!(other).enabled
    end

    test "a refused Set default says why", %{conn: conn, other: other} do
      view = open(conn, "/currencies")

      {1, _} =
        Currency
        |> where([c], c.uuid == ^other.uuid)
        |> Repo.update_all(set: [exchange_rate: Decimal.new(0)])

      assert press(view, other, "set_default") =~
               "exchange rate of this currency is missing or zero"

      refute Repo.reload!(other).is_default
    end

    # A site may have this already: nothing stopped it before.
    test "a default that is already off can be edited and switched on",
         %{conn: conn, base: base} do
      {1, _} =
        Currency
        |> where([c], c.uuid == ^base.uuid)
        |> Repo.update_all(set: [enabled: false])

      off = Repo.reload!(base)
      assert {:ok, renamed} = Billing.update_currency(off, %{name: "US Dollar"})
      refute renamed.enabled

      view = open(conn, "/currencies")
      press(view, base, "enable_currency")

      assert Repo.reload!(base).enabled
    end

    test "a switched off currency made the default is switched on with it",
         %{conn: conn, other: other} do
      {:ok, _} = Billing.update_currency(other, %{enabled: false})
      view = open(conn, "/currencies")

      press(view, other, "set_default")

      assert %{is_default: true, enabled: true} = Repo.reload!(other)
    end

    test "the context does not make a switched off currency the default", %{other: other} do
      {:ok, off} = Billing.update_currency(other, %{enabled: false})

      assert {:error, changeset} = Billing.update_currency(off, %{is_default: true})
      assert %{enabled: [_]} = errors_on(changeset)

      assert {:error, _} =
               Billing.create_currency(%{
                 code: "NOK",
                 name: "Krone",
                 symbol: "kr",
                 is_default: true,
                 enabled: false
               })
    end
  end

  describe "saving a billing profile deleted meanwhile" do
    setup %{user: user} do
      {:ok, profile} =
        Billing.create_billing_profile(user.uuid, %{
          "first_name" => "Ada",
          "last_name" => "Lovelace",
          "country" => "EE"
        })

      %{profile: profile}
    end

    for {page, path, list} <- [
          {"the admin form", "/admin/billing/profiles", "/admin/billing/profiles"},
          {"the customer's form", "/dashboard/billing-profiles", "/dashboard/billing-profiles"}
        ] do
      test "on #{page} goes to the list", %{conn: conn, profile: profile} do
        {:ok, view, _html} = live(conn, "/en" <> unquote(path) <> "/#{profile.uuid}/edit")
        Repo.delete!(profile)

        render_hook(view, "save", %{"billing_profile" => %{"first_name" => "Grace"}})

        assert_redirect(view, unquote(list))
        refute Billing.get_billing_profile(profile.uuid)
      end
    end

    test "the context answers instead of raising", %{profile: profile} do
      Repo.delete!(profile)

      assert {:error, %Ecto.Changeset{}} =
               Billing.update_billing_profile(profile, %{"first_name" => "Grace"})
    end
  end
end
