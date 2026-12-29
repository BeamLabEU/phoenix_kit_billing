defmodule PhoenixKitBilling.SubscriptionStaleRaceTest do
  @moduledoc """
  Extend against a renewal that holds the row. The sandbox shares one connection, so
  this leaves it (`:auto` mode), uses two connections that really race for the row
  lock, and deletes what it committed. `async: false`: the mode is the whole run's.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.{Subscription, SubscriptionType}
  alias PhoenixKitBilling.Test.Repo

  setup do
    Sandbox.mode(Repo, :auto)

    {:ok, user} =
      Auth.register_user(%{
        "email" => "race-#{System.unique_integer([:positive])}@example.com",
        "password" => "password1234567"
      })

    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "race-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR",
        trial_days: 14
      })

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid})

    on_exit(fn ->
      Repo.delete_all(from(s in Subscription, where: s.uuid == ^subscription.uuid))
      Repo.delete_all(from(t in SubscriptionType, where: t.uuid == ^type.uuid))
      Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
      Sandbox.mode(Repo, :manual)
    end)

    %{subscription: Repo.get!(Subscription, subscription.uuid)}
  end

  test "an Extend waits for a renewal that holds the row, then refuses",
       %{subscription: subscription} do
    test_pid = self()
    renewed_end = DateTime.add(subscription.current_period_end, 31, :day)

    # The renewal holds the row lock until it is told to commit.
    renewal =
      Task.async(fn ->
        Repo.transaction(fn ->
          Subscription
          |> where([s], s.uuid == ^subscription.uuid)
          |> lock("FOR UPDATE")
          |> Repo.one!()
          |> Ecto.Changeset.change(current_period_end: renewed_end)
          |> Repo.update!()

          send(test_pid, :renewed)

          receive do
            :commit -> :ok
          end
        end)
      end)

    assert_receive :renewed, 5_000

    extend = Task.async(fn -> Billing.extend_subscription(subscription, 30) end)

    # It cannot answer while the renewal holds the row.
    assert Task.yield(extend, 300) == nil

    send(renewal.pid, :commit)
    assert {:ok, {:ok, :ok}} = Task.yield(renewal, 5_000)
    assert {:ok, {:error, :subscription_changed}} = Task.yield(extend, 5_000)

    assert Repo.get!(Subscription, subscription.uuid).current_period_end == renewed_end
  end
end
