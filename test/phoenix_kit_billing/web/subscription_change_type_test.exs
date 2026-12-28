defmodule PhoenixKitBilling.Web.SubscriptionChangeTypeTest do
  @moduledoc """
  Changing a subscription's plan from its page: the confirm button is enabled
  only by the event of the plan select, so the select has to be able to send it.
  """

  use PhoenixKitBilling.LiveCase

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.PaymentMethod
  alias PhoenixKitBilling.Subscription
  alias PhoenixKitBilling.Test.Repo

  @select ~s(select[name="subscription_type_uuid"])
  @confirm ~s(button[phx-click="change_subscription_type"])

  # A trial, so that signing up charges nothing and needs no payment method.
  defp plan(name, price) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: name,
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new(price),
        currency: "EUR",
        trial_days: 14
      })

    type
  end

  setup %{conn: conn} do
    user = fixture_user()
    current = plan("Current", "5.00")
    other = plan("Other", "7.00")
    chosen = plan("Chosen", "9.00")

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: current.uuid})

    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid))
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

    view
    |> element(~s(button[phx-click="open_change_subscription_type_modal"]))
    |> render_click()

    %{conn: conn, view: view, subscription: subscription, other: other, chosen: chosen}
  end

  defp method!(user_uuid) do
    %PaymentMethod{}
    |> PaymentMethod.changeset(%{
      provider: "stripe",
      provider_payment_method_id: "pm_#{System.unique_integer([:positive])}",
      provider_customer_id: "cus_1",
      user_uuid: user_uuid,
      status: "active"
    })
    |> Repo.insert!()
  end

  defp stored(subscription), do: Repo.get!(Subscription, subscription.uuid)

  defp save(view), do: view |> element("button[phx-click=save]") |> render_click()

  defp choose_and_confirm(view, type) do
    view |> element(@select) |> render_change(%{"subscription_type_uuid" => type.uuid})
    view |> element(@confirm) |> render_click()
  end

  test "the modal says the period stays where it is", %{view: view} do
    assert render(view) =~
             "its price is charged from the next period. The end of the current period does not change."

    refute render(view) =~ "The billing period will be adjusted"
  end

  test "the change is logged with the plan and price before and after", %{
    view: view,
    subscription: subscription,
    chosen: chosen
  } do
    choose_and_confirm(view, chosen)

    assert_activity_logged("billing.subscription_type_changed",
      resource_uuid: subscription.uuid,
      metadata_has: %{
        "previous_subscription_type_uuid" => subscription.subscription_type_uuid,
        "previous_price" => "5.00",
        "previous_currency" => "EUR",
        "subscription_type_uuid" => chosen.uuid,
        "price" => "9.00",
        "currency" => "EUR"
      }
    )
  end

  for {what, change} <- [
        {"paused", quote(do: [status: "paused"])},
        {"set to cancel", quote(do: [cancel_at_period_end: true])},
        {"cancelled", quote(do: [status: "cancelled"])}
      ] do
    test "a subscription #{what} since the page was opened keeps its plan", %{
      view: view,
      subscription: subscription,
      chosen: chosen
    } do
      subscription |> Ecto.Changeset.change(unquote(change)) |> Repo.update!()

      html = choose_and_confirm(view, chosen)

      assert html =~ "plan cannot be changed in its current state"

      assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid ==
               subscription.subscription_type_uuid

      refute_activity_logged("billing.subscription_type_changed")

      # The page shows the subscription as it is now.
      refute has_element?(view, ~s(button[phx-click="open_change_subscription_type_modal"]))
    end
  end

  test "a price changed since the page was opened is shown, and confirmed again", %{
    view: view,
    subscription: subscription,
    chosen: chosen
  } do
    {:ok, _} = Billing.update_subscription_type(chosen, %{price: Decimal.new("11.50")})

    html = choose_and_confirm(view, chosen)

    assert html =~ "have changed since the page was opened"
    assert view |> element(~s(#{@select} option[value="#{chosen.uuid}"])) |> render() =~ "11.50"

    assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid ==
             subscription.subscription_type_uuid

    refute_activity_logged("billing.subscription_type_changed")

    view |> element(@confirm) |> render_click()

    changed = Repo.get!(Subscription, subscription.uuid)
    assert changed.subscription_type_uuid == chosen.uuid
    assert Decimal.equal?(changed.price, "11.50")
  end

  test "a type that was not on the page's list is not taken", %{
    view: view,
    subscription: subscription
  } do
    unlisted = plan("Unlisted", "1.00")

    render_hook(view, "select_new_subscription_type", %{"subscription_type_uuid" => unlisted.uuid})

    html = view |> element(@confirm) |> render_click()

    assert html =~ "This subscription type is no longer offered."
    assert stored(subscription).subscription_type_uuid == subscription.subscription_type_uuid
  end

  describe "the edit form's payment method" do
    setup %{conn: conn, subscription: subscription} do
      [first, second, third] = for _ <- 1..3, do: method!(subscription.user_uuid)

      subscription =
        subscription
        |> Ecto.Changeset.change(payment_method_uuid: first.uuid)
        |> Repo.update!()

      {:ok, form, _html} =
        live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}/edit")

      %{form: form, subscription: subscription, first: first, second: second, third: third}
    end

    defp choose_type(form, type) do
      form
      |> element("form[phx-change=select_subscription_type]")
      |> render_change(%{"subscription_type_uuid" => type.uuid})
    end

    defp choose_method(form, method) do
      form
      |> element("form[phx-change=select_payment_method]")
      |> render_change(%{"payment_method_uuid" => method.uuid})
    end

    test "changes together with the type", %{
      form: form,
      subscription: subscription,
      chosen: chosen,
      second: second
    } do
      choose_type(form, chosen)
      choose_method(form, second)
      save(form)

      changed = stored(subscription)
      assert changed.subscription_type_uuid == chosen.uuid
      assert changed.payment_method_uuid == second.uuid
    end

    test "left alone, is not put back by a second Save", %{
      form: form,
      subscription: subscription,
      chosen: chosen,
      second: second
    } do
      subscription |> Ecto.Changeset.change(payment_method_uuid: second.uuid) |> Repo.update!()
      {:ok, _} = Billing.update_subscription_type(chosen, %{price: Decimal.new("11.50")})

      choose_type(form, chosen)
      save(form)
      save(form)

      changed = stored(subscription)
      assert changed.subscription_type_uuid == chosen.uuid
      assert changed.payment_method_uuid == second.uuid
    end

    test "changed, does not put back a type left alone", %{
      form: form,
      subscription: subscription,
      chosen: chosen,
      first: first,
      second: second,
      third: third
    } do
      {:ok, _} = Billing.change_subscription_type(subscription, chosen.uuid)
      choose_method(form, second)
      {:ok, _} = Billing.remove_payment_method(second)

      save(form)

      refute has_element?(form, ~s(option[value="#{second.uuid}"]))
      assert has_element?(form, ~s(option[value="#{first.uuid}"][selected]))

      choose_method(form, third)
      save(form)

      changed = stored(subscription)
      assert changed.subscription_type_uuid == chosen.uuid
      assert changed.payment_method_uuid == third.uuid
    end
  end

  describe "from the edit form" do
    setup %{conn: conn, subscription: subscription, chosen: chosen} do
      {:ok, view, _html} =
        live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}/edit")

      view
      |> element("form[phx-change=select_subscription_type]")
      |> render_change(%{"subscription_type_uuid" => chosen.uuid})

      %{form: view}
    end

    test "a type that was not on the page's list is not taken", %{
      form: form,
      subscription: subscription
    } do
      unlisted = plan("Unlisted", "1.00")

      render_hook(form, "select_subscription_type", %{"subscription_type_uuid" => unlisted.uuid})

      assert save(form) =~ "This subscription type is no longer offered."
      assert stored(subscription).subscription_type_uuid == subscription.subscription_type_uuid
    end

    test "the plan changes, and the log says from what to what", %{
      form: form,
      subscription: subscription,
      chosen: chosen
    } do
      save(form)

      changed = Repo.get!(Subscription, subscription.uuid)
      assert changed.subscription_type_uuid == chosen.uuid
      assert Decimal.equal?(changed.price, "9.00")

      assert_activity_logged("billing.subscription_updated",
        resource_uuid: subscription.uuid,
        metadata_has: %{
          "previous_subscription_type_uuid" => subscription.subscription_type_uuid,
          "previous_price" => "5.00",
          "previous_currency" => "EUR",
          "subscription_type_uuid" => chosen.uuid,
          "price" => "9.00",
          "currency" => "EUR"
        }
      )
    end

    test "a price changed since it was opened is shown, and saved again", %{
      form: form,
      subscription: subscription,
      chosen: chosen
    } do
      {:ok, _} = Billing.update_subscription_type(chosen, %{price: Decimal.new("11.50")})

      html = save(form)

      assert html =~ "have changed since the page was opened"
      assert html =~ "11.50"
      refute_activity_logged("billing.subscription_updated")

      assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid ==
               subscription.subscription_type_uuid

      save(form)

      assert Decimal.equal?(Repo.get!(Subscription, subscription.uuid).price, "11.50")
    end
  end

  test "a plan withdrawn since the page was opened is not taken", %{
    view: view,
    subscription: subscription,
    chosen: chosen
  } do
    {:ok, _} = Billing.update_subscription_type(chosen, %{active: false})

    html = choose_and_confirm(view, chosen)

    assert html =~ "This subscription type is no longer offered."

    assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid ==
             subscription.subscription_type_uuid
  end

  # An invoice made before its length was recorded: see
  # `PhoenixKitBilling.SubscriptionPeriodLengthTest`.
  defp open_unrecorded_invoice(subscription) do
    {:ok, _} =
      Billing.create_invoice(subscription.user_uuid, %{
        subscription_uuid: subscription.uuid,
        status: "sent",
        currency: "EUR",
        total: Decimal.new("5.00"),
        metadata: %{"period_end" => DateTime.to_iso8601(subscription.current_period_end)}
      })
  end

  defp yearly do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Yearly",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("50.00"),
        currency: "EUR",
        interval: "year"
      })

    type
  end

  test "the page says what to do with an invoice that holds the change back", %{
    conn: conn,
    subscription: subscription
  } do
    open_unrecorded_invoice(subscription)
    type = yearly()
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}")

    view
    |> element(~s(button[phx-click="open_change_subscription_type_modal"]))
    |> render_click()

    assert choose_and_confirm(view, type) =~ "void that invoice, or record its payment"

    assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid ==
             subscription.subscription_type_uuid
  end

  test "so does the edit form", %{conn: conn, subscription: subscription} do
    open_unrecorded_invoice(subscription)
    type = yearly()

    {:ok, view, _html} =
      live(conn, "/en/admin/billing/subscriptions/#{subscription.uuid}/edit")

    view
    |> element("form[phx-change=select_subscription_type]")
    |> render_change(%{"subscription_type_uuid" => type.uuid})

    assert view |> element("button[phx-click=save]") |> render_click() =~
             "void that invoice, or record its payment"

    assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid ==
             subscription.subscription_type_uuid
  end

  # The browser client throws "form events require the input to be inside a
  # form" for a phx-change field with no form, and sends nothing. LiveViewTest
  # delivers the event anyway, so the markup is what has to be checked.
  test "the plan select sits in a form", %{view: view} do
    doc = view |> render() |> LazyHTML.from_fragment()
    fields = LazyHTML.query(doc, ":is(input, select, textarea)[phx-change]")
    in_forms = LazyHTML.query(doc, "form :is(input, select, textarea)[phx-change]")

    assert LazyHTML.attribute(in_forms, "name") == LazyHTML.attribute(fields, "name")
    assert has_element?(view, "form#change-subscription-type-form #{@select}")
  end

  test "the chosen plan, and no other, is what the subscription changes to", %{
    view: view,
    subscription: subscription,
    other: other,
    chosen: chosen
  } do
    assert has_element?(view, @confirm <> "[disabled]")
    assert has_element?(view, ~s(#{@select} option[value="#{other.uuid}"]))

    view
    |> element(@select)
    |> render_change(%{"subscription_type_uuid" => chosen.uuid})

    refute has_element?(view, @confirm <> "[disabled]")

    view |> element(@confirm) |> render_click()

    changed = Repo.get!(Subscription, subscription.uuid)
    assert changed.subscription_type_uuid == chosen.uuid
    assert Decimal.equal?(changed.price, chosen.price)
  end
end
