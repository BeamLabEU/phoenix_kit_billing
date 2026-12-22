defmodule PhoenixKitBilling.Integration.AssignOrderUserTest do
  @moduledoc """
  `assign_order_user/3` gives an order without a user to one, whatever the
  order's status, together with its invoices and their payments that have no
  user. Amounts, status and billing snapshot stay as they are.
  """

  use PhoenixKitBilling.DataCase, async: true

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Events, Invoice, Order, Transaction}
  alias PhoenixKitBilling.Test.Repo

  @statuses ~w(draft pending confirmed paid cancelled refunded)

  setup do
    {:ok, user: fixture_user()}
  end

  defp guest_order(attrs \\ %{}) do
    {:ok, order} =
      Billing.create_order(
        Map.merge(
          %{
            "total" => Decimal.new("99.00"),
            "subtotal" => Decimal.new("99.00"),
            "currency" => "EUR",
            "billing_snapshot" => %{"email" => "guest@example.com"},
            "line_items" => [%{"name" => "Item", "total" => "99.00"}]
          },
          attrs
        )
      )

    order
  end

  defp sent_invoice_for(order) do
    {:ok, invoice} = Billing.create_invoice_from_order(order)
    {:ok, sent} = invoice |> Invoice.status_changeset("sent") |> Repo.update()
    sent
  end

  defp order_in("draft"), do: guest_order()
  defp order_in("pending"), do: guest_order(%{"status" => "pending"})

  defp order_in("confirmed") do
    {:ok, confirmed} = Billing.confirm_order(guest_order())
    confirmed
  end

  defp order_in("paid") do
    {:ok, paid} = Billing.mark_order_paid(order_in("confirmed"))
    paid
  end

  defp order_in("cancelled") do
    {:ok, cancelled} = Billing.cancel_order(order_in("confirmed"), "no longer wanted")
    cancelled
  end

  defp order_in("refunded") do
    {:ok, refunded} = Billing.mark_order_refunded(order_in("paid"))
    refunded
  end

  defp transactions_of(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid, order_by: t.amount))
  end

  defp order_events(uuid, acc \\ []) do
    receive do
      {event, %Order{uuid: ^uuid} = order} -> order_events(uuid, [{event, order} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @untouched ~w(status order_number line_items subtotal tax_amount tax_rate discount_amount
                total currency billing_snapshot billing_profile_uuid payment_method notes
                internal_notes confirmed_at paid_at cancelled_at inserted_at)a

  describe "assign_order_user/3" do
    for status <- @statuses do
      test "a #{status} order gets the user and nothing else about it changes", %{user: user} do
        order = order_in(unquote(status))
        before = Billing.get_order!(order.uuid)
        assert before.status == unquote(status)
        assert before.user_uuid == nil

        assert {:ok, assigned} = Billing.assign_order_user(order, user.uuid)

        stored = Billing.get_order!(order.uuid)
        assert assigned.user_uuid == user.uuid
        assert stored.user_uuid == user.uuid
        assert Order.revision(stored) == Order.revision(before) + 1
        assert Order.revision(assigned) == Order.revision(stored)
        assert Map.take(stored, @untouched) == Map.take(before, @untouched)
        assert Map.delete(stored.metadata, "revision") == Map.delete(before.metadata, "revision")
      end
    end

    test "takes the order's uuid as well, and a user struct", %{user: user} do
      order = guest_order()

      assert {:ok, assigned} = Billing.assign_order_user(order.uuid, user)
      assert assigned.user_uuid == user.uuid
    end

    test "gives the userless invoices and their payments to the user", %{user: user} do
      order = order_in("confirmed")
      invoice = sent_invoice_for(order)
      {:ok, _} = Billing.record_payment(invoice, %{amount: "40.00"}, nil)
      {:ok, _} = Billing.record_refund(invoice_of(invoice), %{amount: "10.00"}, nil)
      assert Enum.map(transactions_of(invoice), & &1.user_uuid) == [nil, nil]

      assert {:ok, _} = Billing.assign_order_user(order, user.uuid)

      stored = invoice_of(invoice)
      assert stored.user_uuid == user.uuid
      assert stored.paid_amount == Decimal.new("30.00")
      assert stored.status == "sent"
      assert Enum.map(transactions_of(invoice), & &1.user_uuid) == [user.uuid, user.uuid]

      assert Enum.map(Billing.list_user_invoices(user.uuid), & &1.uuid) == [invoice.uuid]
    end

    test "a void invoice and one in the trash follow their order", %{user: user} do
      order = order_in("confirmed")
      {:ok, void} = Billing.void_invoice(sent_invoice_for(order))
      {:ok, draft} = Billing.create_invoice_from_order(order)
      {:ok, trashed} = Billing.trash_invoice(draft)

      assert {:ok, _} = Billing.assign_order_user(order, user.uuid)

      assert invoice_of(void).user_uuid == user.uuid
      assert invoice_of(trashed).user_uuid == user.uuid
      assert invoice_of(trashed).trashed_at == trashed.trashed_at
    end

    test "a payment an admin recorded keeps the admin's name", %{user: user} do
      admin = fixture_user()
      order = order_in("confirmed")
      invoice = sent_invoice_for(order)
      {:ok, _} = Billing.record_payment(invoice, %{amount: "99.00"}, admin)

      assert {:ok, _} = Billing.assign_order_user(order, user.uuid)

      assert [%{user_uuid: recorded_by}] = transactions_of(invoice)
      assert recorded_by == admin.uuid
    end

    test "an invoice of another user and its payments are left alone", %{user: user} do
      other = fixture_user()
      order = order_in("confirmed")
      {:ok, theirs} = Billing.create_invoice_from_order(order)
      {:ok, theirs} = theirs |> Ecto.Changeset.change(user_uuid: other.uuid) |> Repo.update()
      {:ok, theirs} = theirs |> Invoice.status_changeset("sent") |> Repo.update()
      {:ok, payment} = Billing.record_payment(theirs, %{amount: "5.00"}, nil)
      Repo.query!("UPDATE phoenix_kit_transactions SET user_uuid = NULL")

      assert {:ok, _} = Billing.assign_order_user(order, user.uuid)

      assert invoice_of(theirs).user_uuid == other.uuid
      assert Repo.get!(Transaction, payment.uuid).user_uuid == nil
    end

    test "an order with another user is refused and nothing is written", %{user: user} do
      owner = fixture_user()
      order = guest_order()
      invoice = sent_invoice_for(order)
      {:ok, _} = Billing.assign_order_user(order, owner.uuid)
      before = Billing.get_order!(order.uuid)
      # An invoice still without a user: the refusal must not take it either.
      {:ok, stray} =
        Billing.create_guest_invoice(%{"email" => "guest@example.com"}, %{
          "order_uuid" => order.uuid,
          "total" => "99.00",
          "currency" => "EUR"
        })

      assert stray.user_uuid == nil

      assert Billing.assign_order_user(order, user.uuid) == {:error, :already_assigned}

      assert Billing.get_order!(order.uuid) == before
      assert invoice_of(invoice).user_uuid == owner.uuid
      assert invoice_of(stray).user_uuid == nil
      assert_activity_logged("billing.order_user_assigned", resource_uuid: order.uuid)
    end

    test "a repeat for the same user changes, announces and logs nothing", %{user: user} do
      order = guest_order()
      {:ok, _} = Billing.assign_order_user(order, user.uuid)
      before = Billing.get_order!(order.uuid)
      Events.subscribe_orders()

      assert {:ok, again} = Billing.assign_order_user(order, user.uuid)

      assert again.user_uuid == user.uuid
      assert Billing.get_order!(order.uuid) == before
      assert order_events(order.uuid) == []
      assert_activity_logged("billing.order_user_assigned", resource_uuid: order.uuid)
    end

    test "an invoice made from a struct read before gets the stored order's user", %{user: user} do
      stale = order_in("confirmed")
      {:ok, _} = Billing.assign_order_user(stale, user.uuid)

      {:ok, late} = Billing.create_invoice_from_order(stale)

      assert late.user_uuid == user.uuid
      assert invoice_of(late).user_uuid == user.uuid
    end

    test "a repeat gives the user an invoice linked to the order with no user", %{user: user} do
      order = order_in("confirmed")
      {:ok, _} = Billing.assign_order_user(order, user.uuid)

      {:ok, linked} =
        Billing.create_guest_invoice(%{"email" => "guest@example.com"}, %{
          "order_uuid" => order.uuid,
          "total" => "99.00",
          "currency" => "EUR"
        })

      assert linked.user_uuid == nil
      revision = Order.revision(Billing.get_order!(order.uuid))
      Events.subscribe_orders()

      assert {:ok, _} = Billing.assign_order_user(order, user.uuid)

      assert invoice_of(linked).user_uuid == user.uuid
      assert Order.revision(Billing.get_order!(order.uuid)) == revision
      assert order_events(order.uuid) == []

      assert_activity_logged("billing.order_user_assigned",
        resource_uuid: order.uuid,
        metadata_has: %{"invoices" => 1, "transactions" => 0}
      )
    end

    test "an inactive or API-only account is refused and nothing is written" do
      order = guest_order()

      for fields <- [[is_active: false], [api_only: true]] do
        user = with_fields(fixture_user(), fields)

        assert Billing.assign_order_user(order, user.uuid) == {:error, :user_not_assignable}
        assert Billing.assign_order_user(order, user) == {:error, :user_not_assignable}
      end

      assert Billing.get_order!(order.uuid).user_uuid == nil
      refute_activity_logged("billing.order_user_assigned", resource_uuid: order.uuid)
    end

    test "a managed organization can be given an order" do
      organization =
        with_fields(fixture_user(),
          account_type: "organization",
          managed_by_members: true,
          contact_email: "office@example.com"
        )

      assert {:ok, order} = Billing.assign_order_user(guest_order(), organization.uuid)
      assert order.user_uuid == organization.uuid
    end

    test "broadcasts order updated on the orders topic and the new user's", %{user: user} do
      order = guest_order()
      Events.subscribe_orders()
      Events.subscribe_user_orders(user.uuid)

      {:ok, _} = Billing.assign_order_user(order, user.uuid)

      assert [{:order_updated, first}, {:order_updated, second}] = order_events(order.uuid)
      assert first.user_uuid == user.uuid
      assert second.user_uuid == user.uuid
    end

    test "logs who did it, with uuids and counts only", %{user: user} do
      actor = fixture_user()
      order = order_in("paid")

      {:ok, _} =
        Billing.assign_order_user(order, user.uuid, actor_uuid: actor.uuid, actor_role: "Admin")

      row =
        assert_activity_logged("billing.order_user_assigned",
          resource_uuid: order.uuid,
          actor_uuid: actor.uuid
        )

      assert row.mode == "manual"
      assert row.resource_type == "order"

      assert row.metadata == %{
               "actor_role" => "Admin",
               "order_number" => order.order_number,
               "status" => "paid",
               "user_uuid" => user.uuid,
               "invoices" => 0,
               "transactions" => 0
             }
    end

    test "without an actor it is logged as automatic", %{user: user} do
      order = guest_order()
      {:ok, _} = Billing.assign_order_user(order, user.uuid)

      row = assert_activity_logged("billing.order_user_assigned", resource_uuid: order.uuid)
      assert row.mode == "auto"
      assert row.actor_uuid == nil
    end

    test "merges the caller's metadata in the same revision", %{user: user} do
      order = guest_order(%{"metadata" => %{"claim" => "token", "source" => "shop"}})
      {:ok, confirmed} = Billing.confirm_order(order)
      {:ok, cancelled} = Billing.cancel_order(confirmed)
      before = Billing.get_order!(cancelled.uuid)

      {:ok, _} =
        Billing.assign_order_user(cancelled, user.uuid,
          metadata: %{
            :claimed_at => "2026-01-01",
            "claim" => nil,
            "revision" => 100,
            "sync" => %{"state" => "synced"},
            "cancelled_from" => "draft"
          }
        )

      stored = Billing.get_order!(cancelled.uuid)
      assert stored.metadata["claimed_at"] == "2026-01-01"
      assert stored.metadata["source"] == "shop"
      refute Map.has_key?(stored.metadata, "claim")
      refute Map.has_key?(stored.metadata, "sync")
      assert stored.metadata["cancelled_from"] == "confirmed"
      assert Order.revision(stored) == Order.revision(before) + 1
    end

    test "an order in the trash is refused", %{user: user} do
      {:ok, trashed} = Billing.trash_order(guest_order())

      assert Billing.assign_order_user(trashed, user.uuid) == {:error, :order_trashed}
      assert Billing.get_order!(trashed.uuid).user_uuid == nil
      refute_activity_logged("billing.order_user_assigned", resource_uuid: trashed.uuid)
    end

    test "an unknown order or user is refused", %{user: user} do
      order = guest_order()

      assert Billing.assign_order_user(Ecto.UUID.generate(), user.uuid) == {:error, :not_found}
      assert Billing.assign_order_user("nope", user.uuid) == {:error, :not_found}
      assert Billing.assign_order_user(nil, user.uuid) == {:error, :not_found}

      for unknown <- [Ecto.UUID.generate(), "nope", nil] do
        assert Billing.assign_order_user(order, unknown) == {:error, :user_not_found}
      end

      assert Billing.get_order!(order.uuid).user_uuid == nil
    end

    test "works inside a caller's transaction, and a refusal leaves it usable", %{user: user} do
      order = guest_order()
      {:ok, trashed} = Billing.trash_order(guest_order())
      other = fixture_user()

      assert {:ok, {first, second, third}} =
               Repo.transaction(fn ->
                 {
                   Billing.assign_order_user(trashed, user.uuid),
                   Billing.assign_order_user(order, user.uuid),
                   Billing.assign_order_user(order, other.uuid)
                 }
               end)

      assert first == {:error, :order_trashed}
      assert {:ok, _} = second
      assert third == {:error, :already_assigned}
      assert Billing.get_order!(order.uuid).user_uuid == user.uuid
    end
  end

  defp invoice_of(%Invoice{uuid: uuid}), do: Repo.get!(Invoice, uuid)

  # The account states the public registration cannot produce.
  defp with_fields(user, fields), do: user |> Ecto.Changeset.change(fields) |> Repo.update!()
end
