defmodule PhoenixKitBilling.Web.AssignOrderUserTest do
  @moduledoc """
  The detail page of an order without a user offers "Assign to user" to an
  operator who may manage orders: they search, pick and confirm.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKitBilling, as: Billing

  setup %{conn: conn} do
    admin = fixture_user()
    customer = fixture_user(%{"email" => "findme-#{System.unique_integer([:positive])}@ex.com"})
    conn = put_test_scope(conn, fake_scope(user_uuid: admin.uuid, email: admin.email))
    {:ok, conn: conn, admin: admin, customer: customer}
  end

  defp guest_order do
    {:ok, order} =
      Billing.create_order(%{
        "total" => Decimal.new("99.00"),
        "currency" => "EUR",
        "billing_snapshot" => %{"email" => "g@example.com"}
      })

    {:ok, confirmed} = Billing.confirm_order(order)
    {:ok, paid} = Billing.mark_order_paid(confirmed)
    paid
  end

  defp path(order), do: "/en/admin/billing/orders/#{order.uuid}"

  test "searches, picks and gives a paid guest order to the user", %{
    conn: conn,
    admin: admin,
    customer: customer
  } do
    order = guest_order()
    {:ok, view, _html} = live(conn, path(order))

    refute has_element?(view, "#assign-user-modal")
    view |> element("#assign-user-button") |> render_click()
    assert has_element?(view, "#assign-user-search[phx-hook=SearchPicker]")
    assert has_element?(view, "#assign-user-form button[type=submit][disabled]")

    render_hook(view, "picker_search", %{"q" => "findme", "limit" => 8})

    assert_push_event(view, "picker_results", %{q: "findme", results: [row], has_more: false})
    assert row.uuid == customer.uuid
    assert row.label == customer.email

    render_hook(view, "picker_pick", %{"uuid" => customer.uuid, "label" => row.label})
    assert has_element?(view, "#assign-user-modal [data-picker-chosen]", customer.email)

    view |> form("#assign-user-form") |> render_submit()

    refute has_element?(view, "#assign-user-modal")
    refute has_element?(view, "#assign-user-button")
    assert has_element?(view, "#flash-info", "Order assigned to the user")
    assert Billing.get_order!(order.uuid).user_uuid == customer.uuid

    assert_activity_logged("billing.order_user_assigned",
      resource_uuid: order.uuid,
      actor_uuid: admin.uuid
    )
  end

  test "says why when the order was given away meanwhile", %{conn: conn, customer: customer} do
    order = guest_order()
    {:ok, view, _html} = live(conn, path(order))
    view |> element("#assign-user-button") |> render_click()
    render_hook(view, "picker_pick", %{"uuid" => customer.uuid, "label" => customer.email})

    {:ok, _} = Billing.assign_order_user(order, fixture_user().uuid)
    view |> form("#assign-user-form") |> render_submit()

    assert has_element?(view, "#flash-error", "This order already belongs to another user.")
    assert Billing.get_order!(order.uuid).user_uuid != customer.uuid
  end

  test "an order with a user, or in the trash, offers nothing", %{conn: conn, customer: customer} do
    {:ok, owned} =
      Billing.create_order(customer, %{
        "total" => Decimal.new("1.00"),
        "currency" => "EUR",
        "billing_snapshot" => %{"email" => "g@example.com"}
      })

    {:ok, view, _html} = live(conn, path(owned))
    refute has_element?(view, "#assign-user-button")

    {:ok, draft} =
      Billing.create_order(%{
        "total" => Decimal.new("1.00"),
        "currency" => "EUR",
        "billing_snapshot" => %{"email" => "g@example.com"}
      })

    {:ok, trashed} = Billing.trash_order(draft)
    {:ok, view, _html} = live(conn, path(trashed))
    refute has_element?(view, "#assign-user-button")
  end

  test "an operator without manage_orders does not reach the page", %{conn: conn} do
    order = guest_order()
    conn = put_test_scope(conn, fake_scope(roles: ["Employee"], permissions: ["billing"]))

    assert {:error, {:live_redirect, %{to: to}}} = live(conn, path(order))
    assert to =~ "/admin/billing"
  end
end
