defmodule PhoenixKitBilling.Web.AssignOrderUserTest do
  @moduledoc """
  The detail page of an order without a user offers "Assign to user" to an
  operator who may manage orders: they search, pick and confirm.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Test.Repo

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

  defp with_fields(user, fields),
    do: user |> Ecto.Changeset.change(fields) |> Repo.update!()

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

  # The operator held manage_orders at mount and lost it while the page stayed
  # open: only the check inside each handler can stop the event now.
  defp revoke_manage_orders(view, admin) do
    revoked = fake_scope(user_uuid: admin.uuid, roles: ["Employee"], permissions: ["billing"])

    :sys.replace_state(view.pid, fn state ->
      update_in(state.socket.assigns, &Map.put(&1, :phoenix_kit_current_scope, revoked))
    end)
  end

  describe "with manage_orders revoked on the open page" do
    setup %{conn: conn} do
      order = guest_order()
      {:ok, view, _html} = live(conn, path(order))
      {:ok, order: order, view: view}
    end

    test "the dialog does not open", %{view: view, admin: admin} do
      revoke_manage_orders(view, admin)

      render_hook(view, "open_assign_modal", %{})

      assert has_element?(view, "#flash-error", "permission")
      refute has_element?(view, "#assign-user-modal")
    end

    test "the search answers nothing", %{view: view, admin: admin} do
      view |> element("#assign-user-button") |> render_click()
      revoke_manage_orders(view, admin)

      render_hook(view, "picker_search", %{"q" => "findme", "limit" => 8})

      assert has_element?(view, "#flash-error", "permission")
      refute_push_event(view, "picker_results", %{})
    end

    test "nobody can be picked", %{view: view, admin: admin, customer: customer} do
      view |> element("#assign-user-button") |> render_click()
      revoke_manage_orders(view, admin)

      render_hook(view, "picker_pick", %{"uuid" => customer.uuid, "label" => customer.email})

      assert has_element?(view, "#flash-error", "permission")
      refute has_element?(view, "#assign-user-modal [data-picker-chosen]", customer.email)
      assert has_element?(view, "#assign-user-form button[type=submit][disabled]")
    end

    test "a picked user is not given the order", %{
      view: view,
      order: order,
      admin: admin,
      customer: customer
    } do
      view |> element("#assign-user-button") |> render_click()
      render_hook(view, "picker_pick", %{"uuid" => customer.uuid, "label" => customer.email})
      revoke_manage_orders(view, admin)

      render_hook(view, "assign_user", %{})

      assert has_element?(view, "#flash-error", "permission")
      assert Billing.get_order!(order.uuid).user_uuid == nil
      refute_activity_logged("billing.order_user_assigned", resource_uuid: order.uuid)
    end
  end

  test "events without the dialog's shape change nothing", %{conn: conn} do
    order = guest_order()
    {:ok, view, _html} = live(conn, path(order))
    view |> element("#assign-user-button") |> render_click()

    for {event, params} <- [
          {"picker_search", %{}},
          {"picker_search", %{"q" => %{"a" => "b"}}},
          {"picker_pick", %{}},
          {"picker_pick", %{"uuid" => ["x"]}},
          {"assign_user", %{"uuid" => Ecto.UUID.generate()}}
        ] do
      render_hook(view, event, params)
    end

    refute_push_event(view, "picker_results", %{})
    assert has_element?(view, "#assign-user-form button[type=submit][disabled]")

    render_hook(view, "picker_pick", %{"uuid" => "not-a-uuid"})
    assert has_element?(view, "#flash-error", "User not found.")
    assert Billing.get_order!(order.uuid).user_uuid == nil
  end

  test "inactive and API-only accounts are not offered and cannot be picked", %{
    conn: conn,
    customer: customer
  } do
    inactive = with_fields(fixture_user(%{"email" => "findme-off@ex.com"}), is_active: false)
    service = with_fields(fixture_user(%{"email" => "findme-api@ex.com"}), api_only: true)

    order = guest_order()
    {:ok, view, _html} = live(conn, path(order))
    view |> element("#assign-user-button") |> render_click()

    render_hook(view, "picker_search", %{"q" => "findme", "limit" => 8})
    assert_push_event(view, "picker_results", %{results: rows})
    assert Enum.map(rows, & &1.uuid) == [customer.uuid]

    for user <- [inactive, service] do
      render_hook(view, "picker_pick", %{"uuid" => user.uuid})
      assert has_element?(view, "#flash-error", "cannot be given an order")
      assert has_element?(view, "#assign-user-form button[type=submit][disabled]")
    end
  end

  test "inactive matches do not crowd an active one out of the search", %{conn: conn} do
    # Older than the rest, so that only the filter in SQL keeps it in the rows.
    active =
      with_fields(fixture_user(%{"email" => "crowd-zz@ex.com"}),
        inserted_at: ~U[2020-01-01 00:00:00Z]
      )

    for n <- 1..11 do
      with_fields(fixture_user(%{"email" => "crowd-#{n}@ex.com"}), is_active: false)
    end

    {:ok, view, _html} = live(conn, path(guest_order()))
    view |> element("#assign-user-button") |> render_click()

    render_hook(view, "picker_search", %{"q" => "crowd", "limit" => 8})

    assert_push_event(view, "picker_results", %{results: [row]})
    assert row.uuid == active.uuid
  end

  test "a search under two characters answers nothing", %{conn: conn} do
    # A match for the one-letter search below, which is two bytes long.
    with_fields(fixture_user(), first_name: "Жанна")

    {:ok, view, _html} = live(conn, path(guest_order()))
    view |> element("#assign-user-button") |> render_click()

    for query <- ["", " f ", "Ж"] do
      render_hook(view, "picker_search", %{"q" => query, "limit" => 8})
      assert_push_event(view, "picker_results", %{q: ^query, results: []})
    end
  end

  test "a managed organization without a contact address is shown by its name", %{conn: conn} do
    organization =
      with_fields(fixture_user(),
        account_type: "organization",
        managed_by_members: true,
        organization_name: "Nomail Org"
      )

    {:ok, view, _html} = live(conn, path(guest_order()))
    view |> element("#assign-user-button") |> render_click()

    render_hook(view, "picker_search", %{"q" => "Nomail", "limit" => 8})
    assert_push_event(view, "picker_results", %{results: [row]})
    assert row.label == "Nomail Org"
    assert row.sublabel == nil

    render_hook(view, "picker_pick", %{"uuid" => organization.uuid})
    assert has_element?(view, "#assign-user-modal [data-picker-chosen]", "Nomail Org")
    refute render(view) =~ organization.email
  end

  test "a managed organization is shown with its contact address", %{conn: conn} do
    organization =
      with_fields(fixture_user(),
        account_type: "organization",
        managed_by_members: true,
        organization_name: "Findorg",
        contact_email: "findorg-office@example.com"
      )

    order = guest_order()
    {:ok, view, _html} = live(conn, path(order))
    view |> element("#assign-user-button") |> render_click()

    render_hook(view, "picker_search", %{"q" => "findorg", "limit" => 8})
    assert_push_event(view, "picker_results", %{results: [row]})
    assert row.label == "findorg-office@example.com"

    render_hook(view, "picker_pick", %{"uuid" => organization.uuid})

    assert has_element?(
             view,
             "#assign-user-modal [data-picker-chosen]",
             "findorg-office@example.com"
           )
  end

  describe "the order edit form" do
    setup do
      {:ok, order} =
        Billing.create_order(%{
          "total" => Decimal.new("1.00"),
          "currency" => "EUR",
          "billing_snapshot" => %{"email" => "g@example.com"},
          "line_items" => [%{"name" => "Item", "quantity" => 1, "unit_price" => "1.00"}]
        })

      {:ok, order: order}
    end

    test "saved from before an assignment, it keeps the order's user", %{
      conn: conn,
      order: order,
      customer: customer
    } do
      {:ok, view, _html} = live(conn, path(order) <> "/edit")
      {:ok, _} = Billing.assign_order_user(order, customer.uuid)

      view |> form("form[phx-submit=save]") |> render_submit()

      assert Billing.get_order!(order.uuid).user_uuid == customer.uuid
    end

    test "a user the operator picks is still saved", %{
      conn: conn,
      order: order,
      customer: customer
    } do
      {:ok, view, _html} = live(conn, path(order) <> "/edit")
      render_hook(view, "select_user", %{"user_uuid" => customer.uuid})

      view |> form("form[phx-submit=save]") |> render_submit()

      assert Billing.get_order!(order.uuid).user_uuid == customer.uuid
    end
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
