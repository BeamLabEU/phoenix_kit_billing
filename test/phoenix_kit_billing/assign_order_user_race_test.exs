defmodule PhoenixKitBilling.AssignOrderUserRaceTest do
  @moduledoc """
  Giving a guest order to a user against paying its invoice and creating one,
  under real concurrency (separate connections, outside the sandbox;
  `async: false` because it changes the sandbox mode for the run).

  A deadlock would surface here as a `Postgrex.Error` from one of the two calls.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Ecto.Query
  import PhoenixKitBilling.Test.LockWait

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Invoice, Order, Transaction}
  alias PhoenixKitBilling.Test.Repo

  setup do
    Sandbox.mode(Repo, :auto)
    PhoenixKit.Settings.update_setting("billing_enabled", "true")

    {:ok, user} =
      Auth.register_user(%{
        "email" => "assign-race-#{System.unique_integer([:positive])}@example.com",
        "password" => "password1234567"
      })

    {:ok, order} =
      Billing.create_order(%{
        "total" => Decimal.new("10.00"),
        "currency" => "EUR",
        "billing_snapshot" => %{"email" => "g@example.com"},
        "line_items" => [%{"name" => "Item", "total" => "10.00"}]
      })

    {:ok, confirmed} = Billing.confirm_order(order)

    on_exit(fn ->
      invoices = from(i in Invoice, where: i.order_uuid == ^order.uuid, select: i.uuid)
      Repo.delete_all(from(t in Transaction, where: t.invoice_uuid in subquery(invoices)))
      Repo.delete_all(from(i in Invoice, where: i.order_uuid == ^order.uuid))
      Repo.delete_all(from(o in Order, where: o.uuid == ^order.uuid))

      Repo.query!("DELETE FROM phoenix_kit_activities WHERE resource_uuid = $1", [
        Ecto.UUID.dump!(order.uuid)
      ])

      Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
      Sandbox.mode(Repo, :manual)
    end)

    %{order: confirmed, user: user}
  end

  defp sent_invoice(order) do
    {:ok, invoice} = Billing.create_invoice_from_order(order)
    {:ok, sent} = invoice |> Invoice.status_changeset("sent") |> Repo.update()
    sent
  end

  # Runs `fun` in a transaction that stays open, holding what `fun` locked,
  # until told to commit; `then_fun` runs just before the commit.
  defp hold_open(fun, then_fun \\ fn -> :ok end) do
    test_pid = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          result = fun.()
          send(test_pid, {:holding, result})

          receive do
            :commit ->
              then_fun.()
              result
          end
        end)
      end)

    assert_receive {:holding, result}, 5_000
    {task, result}
  end

  defp commit(holder) do
    send(holder.pid, :commit)
    assert {:ok, {:ok, _}} = Task.yield(holder, 5_000)
  end

  defp assert_waits(task, what) do
    :ok = wait_until_a_backend_waits_on_a_lock(200, "#{what} never waited on a lock")
    assert Task.yield(task, 0) == nil
  end

  defp lock_row(schema, uuid, mode) do
    query = from(r in schema, where: r.uuid == ^uuid, select: r.uuid)

    query =
      case mode do
        :update -> lock(query, "FOR UPDATE")
        :no_key_update -> lock(query, "FOR NO KEY UPDATE")
      end

    Repo.one!(query)
  end

  defp assigned(task) do
    assert {:ok, {:ok, %Order{}}} = Task.yield(task, 5_000)
  end

  defp transaction_users(invoice) do
    Repo.all(from(t in Transaction, where: t.invoice_uuid == ^invoice.uuid, select: t.user_uuid))
  end

  test "a payment in flight: the assignment waits and takes its row too", %{
    order: order,
    user: user
  } do
    invoice = sent_invoice(order)

    {payer, {:ok, _}} =
      hold_open(fn -> Billing.record_payment(invoice, %{amount: "10.00"}, nil) end)

    assigner = Task.async(fn -> Billing.assign_order_user(order, user.uuid) end)
    assert_waits(assigner, "the assignment")

    commit(payer)
    assigned(assigner)

    stored = Billing.get_order!(order.uuid)
    assert stored.status == "paid"
    assert stored.user_uuid == user.uuid
    assert Repo.get!(Invoice, invoice.uuid).user_uuid == user.uuid
    assert transaction_users(invoice) == [user.uuid]
  end

  test "an assignment in flight: the payment waits and is recorded for the user", %{
    order: order,
    user: user
  } do
    invoice = sent_invoice(order)

    {assigner, {:ok, _}} = hold_open(fn -> Billing.assign_order_user(order, user.uuid) end)

    payer = Task.async(fn -> Billing.mark_invoice_paid(invoice) end)
    assert_waits(payer, "the payment")

    commit(assigner)
    assert {:ok, {:ok, _paid}} = Task.yield(payer, 5_000)

    assert Billing.get_order!(order.uuid).status == "paid"
    assert Repo.get!(Invoice, invoice.uuid).user_uuid == user.uuid
    assert transaction_users(invoice) == [user.uuid]
  end

  # Paying takes the invoice, then the order. An assignment that took the order
  # first would deadlock with a payment caught between the two.
  test "while it waits for an invoice it holds nothing on the order", %{order: order, user: user} do
    invoice = sent_invoice(order)

    {payer, _} =
      hold_open(
        fn -> lock_row(Invoice, invoice.uuid, :update) end,
        fn -> lock_row(Order, order.uuid, :no_key_update) end
      )

    assigner = Task.async(fn -> Billing.assign_order_user(order, user.uuid) end)
    assert_waits(assigner, "the assignment")

    commit(payer)
    assigned(assigner)
  end

  test "an invoice being created is waited for and given to the user", %{
    order: order,
    user: user
  } do
    {creator, {:ok, invoice}} = hold_open(fn -> Billing.create_invoice_from_order(order) end)

    assigner = Task.async(fn -> Billing.assign_order_user(order, user.uuid) end)
    assert_waits(assigner, "the assignment")

    commit(creator)
    assigned(assigner)

    assert Repo.get!(Invoice, invoice.uuid).user_uuid == user.uuid
  end

  test "a new invoice that is in use is not waited for: nothing is written", %{
    order: order,
    user: user
  } do
    # Holds the order in a way an invoice can still be created beside.
    {order_holder, _} = hold_open(fn -> lock_row(Order, order.uuid, :no_key_update) end)

    assigner = Task.async(fn -> Billing.assign_order_user(order, user.uuid) end)
    assert_waits(assigner, "the assignment")

    # Created after the assignment listed the order's invoices, then held.
    invoice = sent_invoice(order)
    {invoice_holder, _} = hold_open(fn -> lock_row(Invoice, invoice.uuid, :update) end)

    commit(order_holder)
    assert {:ok, {:error, :invoices_busy}} = Task.yield(assigner, 5_000)

    assert Billing.get_order!(order.uuid).user_uuid == nil
    assert Repo.get!(Invoice, invoice.uuid).user_uuid == nil

    commit(invoice_holder)
    assert {:ok, _} = Billing.assign_order_user(order, user.uuid)
    assert Repo.get!(Invoice, invoice.uuid).user_uuid == user.uuid
  end

  test "a user deleted meanwhile: the changeset comes back and nothing is written", %{
    order: order,
    user: user
  } do
    # The user has been looked up by the time the assignment waits for the order.
    {order_holder, _} = hold_open(fn -> lock_row(Order, order.uuid, :no_key_update) end)

    assigner = Task.async(fn -> Billing.assign_order_user(order, user.uuid) end)
    assert_waits(assigner, "the assignment")

    Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
    commit(order_holder)

    assert {:ok, {:error, %Ecto.Changeset{errors: errors}}} = Task.yield(assigner, 5_000)
    assert Keyword.has_key?(errors, :user_uuid)
    assert Billing.get_order!(order.uuid).user_uuid == nil
  end

  test "a user deleted meanwhile leaves a caller's transaction usable", %{
    order: order,
    user: user
  } do
    {order_holder, _} = hold_open(fn -> lock_row(Order, order.uuid, :no_key_update) end)

    caller =
      Task.async(fn ->
        Repo.transaction(fn ->
          refused = Billing.assign_order_user(order, user.uuid)
          # An aborted transaction would refuse this query.
          {refused, Billing.get_order!(order.uuid).status}
        end)
      end)

    assert_waits(caller, "the assignment")

    Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
    commit(order_holder)

    assert {:ok, {:ok, {{:error, %Ecto.Changeset{}}, "confirmed"}}} = Task.yield(caller, 5_000)
    assert Billing.get_order!(order.uuid).user_uuid == nil
  end

  test "two users at once: the second waits, then is refused", %{order: order, user: user} do
    {:ok, other} =
      Auth.register_user(%{
        "email" => "assign-race-other-#{System.unique_integer([:positive])}@example.com",
        "password" => "password1234567"
      })

    on_exit(fn -> Repo.delete_all(from(u in User, where: u.uuid == ^other.uuid)) end)

    {first, {:ok, _}} = hold_open(fn -> Billing.assign_order_user(order, user.uuid) end)

    second = Task.async(fn -> Billing.assign_order_user(order, other.uuid) end)
    assert_waits(second, "the second assignment")

    commit(first)
    assert {:ok, {:error, :already_assigned}} = Task.yield(second, 5_000)
    assert Billing.get_order!(order.uuid).user_uuid == user.uuid
  end
end
