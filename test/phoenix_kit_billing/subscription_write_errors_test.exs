defmodule PhoenixKitBilling.SubscriptionWriteErrorsTest do
  @moduledoc """
  A write the database refuses inside a transaction comes back as the changeset
  that says why, not as `{:error, :rollback}`; and the bounds on a type's interval
  count and on a trial's length.
  """

  use PhoenixKitBilling.DataCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.SubscriptionType
  alias PhoenixKitBilling.Test.Repo

  defp type!(attrs \\ %{}) do
    {:ok, type} =
      Billing.create_subscription_type(
        Map.merge(
          %{
            name: "Plan",
            slug: "plan-#{System.unique_integer([:positive])}",
            price: Decimal.new("5.00"),
            currency: "EUR"
          },
          attrs
        )
      )

    type
  end

  test "editing a type to another's slug says so at the slug" do
    taken = type!()
    type = type!()

    assert {:error, %Ecto.Changeset{} = changeset} =
             Billing.update_subscription_type(type, %{slug: taken.slug})

    assert "has already been taken" in errors_on(changeset).slug
    assert Repo.get!(SubscriptionType, type.uuid).slug == type.slug
  end

  # The package's own schema has no foreign key on these columns, so a row naming
  # nobody is written. A host's schema may have one, and the changeset names it.
  # Rolled back with the test.
  defp add_foreign_key!(column, table) do
    Repo.query!(
      "ALTER TABLE phoenix_kit_subscriptions " <>
        "ADD CONSTRAINT phoenix_kit_subscriptions_#{column}_fkey " <>
        "FOREIGN KEY (#{column}) REFERENCES #{table}(uuid) NOT VALID"
    )
  end

  # A trial, so that nothing is charged and no payment method is needed.
  test "a sign-up a foreign key refuses, for the user, returns the changeset" do
    add_foreign_key!("user_uuid", "phoenix_kit_users")
    type = type!()

    assert {:error, %Ecto.Changeset{} = changeset} =
             Billing.create_subscription(UUIDv7.generate(), %{
               subscription_type_uuid: type.uuid,
               trial_days: 14
             })

    assert errors_on(changeset).user_uuid != []
  end

  test "so does one refused for its billing profile" do
    add_foreign_key!("billing_profile_uuid", "phoenix_kit_billing_profiles")
    type = type!()

    assert {:error, %Ecto.Changeset{} = changeset} =
             Billing.create_subscription(fixture_user().uuid, %{
               subscription_type_uuid: type.uuid,
               billing_profile_uuid: UUIDv7.generate(),
               trial_days: 14
             })

    assert errors_on(changeset).billing_profile_uuid != []
  end

  test "a payment method that does not exist is refused before the write" do
    type = type!()

    assert {:error, :payment_method_not_usable} =
             Billing.create_subscription(fixture_user().uuid, %{
               subscription_type_uuid: type.uuid,
               payment_method_uuid: UUIDv7.generate(),
               trial_days: 14
             })
  end

  describe "a trial's length" do
    defp sign_up(type, days) do
      Billing.create_subscription(fixture_user().uuid, %{
        subscription_type_uuid: type.uuid,
        trial_days: days
      })
    end

    # Twenty digits of days take the date arithmetic minutes, which was spent
    # holding the type's row.
    @tag timeout: 10_000
    test "is refused past the bound, before any date is worked out" do
      type = type!()

      for days <- [366, 99_999_999_999_999_999_999] do
        assert {:error, %Ecto.Changeset{} = changeset} = sign_up(type, days)
        assert errors_on(changeset).trial_days == ["must be less than or equal to 365"]
      end

      assert Billing.list_subscriptions() == []
    end

    test "can be as long as the bound" do
      assert {:ok, %{status: "trialing"}} = sign_up(type!(), 365)
    end

    test "can be as long as a type stored over the bound already gives" do
      type = type!() |> Ecto.Changeset.change(trial_days: 730) |> Repo.update!()

      assert {:ok, %{status: "trialing"}} = sign_up(type, 730)
      assert {:error, %Ecto.Changeset{}} = sign_up(type, 731)
    end

    test "is bounded on a type, and a longer one stored does not stop other edits" do
      for days <- [365, 366] do
        changeset =
          SubscriptionType.changeset(%SubscriptionType{}, %{
            name: "Plan",
            slug: "plan",
            price: Decimal.new("5.00"),
            trial_days: days
          })

        assert changeset.valid? == (days == 365)
      end

      type = type!() |> Ecto.Changeset.change(trial_days: 730) |> Repo.update!()

      assert {:ok, %{name: "Renamed", trial_days: 730}} =
               Billing.update_subscription_type(type, %{
                 "name" => "Renamed",
                 "trial_days" => "730"
               })
    end
  end

  describe "a type's interval count" do
    test "is bounded, like the length an invoice records" do
      for count <- [3650, 3651] do
        changeset =
          SubscriptionType.changeset(%SubscriptionType{}, %{
            name: "Plan",
            slug: "plan",
            price: Decimal.new("5.00"),
            interval_count: count
          })

        assert changeset.valid? == (count == 3650)
      end
    end

    test "stored over the bound does not stop the other fields being edited" do
      type = type!() |> Ecto.Changeset.change(interval_count: 5000) |> Repo.update!()

      assert {:ok, updated} =
               Billing.update_subscription_type(type, %{
                 "name" => "Renamed",
                 "interval_count" => "5000"
               })

      assert updated.name == "Renamed"
      assert updated.interval_count == 5000
    end
  end
end
