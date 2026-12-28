defmodule PhoenixKitBilling.SubscriptionTypeDeleteRaceTest do
  @moduledoc """
  Deleting a subscription type against a sign-up or a plan change that is taking it,
  under real concurrency (separate connections, outside the sandbox; `async: false`
  because it changes the sandbox mode for the run).

  The foreign key is `ON DELETE SET NULL`: a subscriber the delete did not see would be
  left without a plan, and could never be charged.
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
    n = System.unique_integer([:positive])

    {:ok, user} =
      Auth.register_user(%{
        "email" => "type-delete-race-#{n}@example.com",
        "password" => "password1234567"
      })

    [type, other] =
      for name <- ["taken", "other"] do
        {:ok, type} =
          Billing.create_subscription_type(%{
            name: name,
            slug: "delete-race-#{name}-#{n}",
            price: "5.00",
            currency: "EUR",
            trial_days: 14
          })

        type
      end

    on_exit(fn ->
      Repo.delete_all(from(s in Subscription, where: s.user_uuid == ^user.uuid))
      Repo.delete_all(from(t in SubscriptionType, where: t.uuid in ^[type.uuid, other.uuid]))
      Repo.delete_all(from(u in User, where: u.uuid == ^user.uuid))
      Sandbox.mode(Repo, :manual)
    end)

    %{user: user, type: type, other: other}
  end

  test "waits for a sign-up in flight, and is refused", %{user: user, type: type} do
    subscription =
      delete_during(type, fn ->
        Billing.create_subscription(user.uuid, %{subscription_type_uuid: type.uuid})
      end)

    assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid == type.uuid
  end

  test "waits for a plan change in flight, and is refused", context do
    %{user: user, type: type, other: other} = context

    {:ok, subscription} =
      Billing.create_subscription(user.uuid, %{subscription_type_uuid: other.uuid})

    delete_during(type, fn -> Billing.change_subscription_type(subscription, type.uuid) end)

    assert Repo.get!(Subscription, subscription.uuid).subscription_type_uuid == type.uuid
  end

  test "a type that is already gone is an error, not a raise", %{type: type} do
    assert {:ok, _} = Billing.delete_subscription_type(type)
    assert {:error, :subscription_type_not_found} = Billing.delete_subscription_type(type)
  end

  # Runs `take` in a transaction left open while the type is being deleted.
  defp delete_during(type, take) do
    test_pid = self()

    taker =
      Task.async(fn ->
        Repo.transaction(fn ->
          result = take.()
          send(test_pid, :taken)

          receive do
            :commit -> result
          end
        end)
      end)

    assert_receive :taken, 5_000

    deleter = Task.async(fn -> Billing.delete_subscription_type(type) end)
    assert Task.yield(deleter, 300) == nil

    send(taker.pid, :commit)
    assert {:ok, {:ok, {:ok, subscription}}} = Task.yield(taker, 5_000)
    assert {:ok, {:error, :has_active_subscriptions}} = Task.yield(deleter, 5_000)
    subscription
  end
end
