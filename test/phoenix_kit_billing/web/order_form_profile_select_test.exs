defmodule PhoenixKitBilling.Web.OrderFormProfileSelectTest do
  @moduledoc """
  The billing profile select of the order form. An order can have a customer and no
  profile: the select then shows none, not the first one.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing

  @form "form[phx-submit='save']"
  @select "select[name='order[billing_profile_uuid]']"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()

    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace"
      })

    %{conn: put_test_scope(conn, fake_scope()), user: user, profile: profile}
  end

  defp edit(conn, user, attrs) do
    {:ok, order} =
      Billing.create_order(
        user,
        Map.merge(
          %{
            "total" => "10.00",
            "currency" => "EUR",
            "billing_snapshot" => %{"email" => "g@example.com"},
            "line_items" => [%{"name" => "Item", "total" => "10.00"}]
          },
          attrs
        )
      )

    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/#{order.uuid}/edit")
    {view, order}
  end

  test "an order with no profile shows none, and can be saved so", %{conn: conn, user: user} do
    {view, order} = edit(conn, user, %{})

    assert has_element?(view, "#{@select} option[value=''][selected]")
    # A browser would not submit a required select left on the empty option.
    refute has_element?(view, "#{@select}[required]")

    view |> form(@form, %{"order" => %{"notes" => "a note"}}) |> render_submit()

    assert %{notes: "a note", billing_profile_uuid: nil} = Billing.get_order!(order.uuid)
  end

  test "a profile picked for it is saved", %{conn: conn, user: user, profile: profile} do
    {view, order} = edit(conn, user, %{})

    view
    |> element(@select)
    |> render_change(%{"order" => %{"billing_profile_uuid" => profile.uuid}})

    refute has_element?(view, "#{@select} option[value='']")
    view |> form(@form, %{"order" => %{"notes" => "a note"}}) |> render_submit()

    assert Billing.get_order!(order.uuid).billing_profile_uuid == profile.uuid
  end

  test "an order with a profile offers no empty option", %{
    conn: conn,
    user: user,
    profile: profile
  } do
    {view, _order} = edit(conn, user, %{"billing_profile_uuid" => profile.uuid})

    assert has_element?(view, "#{@select} option[value='#{profile.uuid}'][selected]")
    refute has_element?(view, "#{@select} option[value='']")
  end

  test "a new order preselects a profile and asks for one", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, "/en/admin/billing/orders/new")

    view |> element("select[name='user_uuid']") |> render_change(%{"user_uuid" => user.uuid})

    assert has_element?(view, "#{@select}[required]")
    refute has_element?(view, "#{@select} option[value='']")
  end
end
