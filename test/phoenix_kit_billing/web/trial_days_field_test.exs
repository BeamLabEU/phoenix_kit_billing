defmodule PhoenixKitBilling.Web.TrialDaysFieldTest do
  @moduledoc """
  The trial days fields: the type form's limit does not block a type stored with
  more, and the subscription form refuses days it cannot take, keeping them in the
  field.
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Subscription
  alias PhoenixKitBilling.Test.Repo

  @input ~s|input[name="days"]|

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()

    %{conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email)), user: user}
  end

  defp type!(trial_days \\ 0) do
    {:ok, type} =
      Billing.create_subscription_type(%{
        name: "Plan",
        slug: "plan-#{System.unique_integer([:positive])}",
        price: Decimal.new("5.00"),
        currency: "EUR"
      })

    # Over the bound only as a row stored before it.
    type |> Ecto.Changeset.change(trial_days: trial_days) |> Repo.update!()
  end

  describe "the subscription type form" do
    test "limits a new type to 365 days", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/new")

      assert has_element?(view, ~s|input[name="subscription_type[trial_days]"][max="365"]|)
    end

    test "lets a type stored with more keep it", %{conn: conn} do
      type = type!(730)
      {:ok, view, _html} = live(conn, "/en/admin/billing/subscription-types/#{type.uuid}/edit")

      assert has_element?(view, ~s|input[name="subscription_type[trial_days]"][max="730"]|)
    end
  end

  defp form_with_trial(conn, user, type) do
    {:ok, view, _html} = live(conn, "/en/admin/billing/subscriptions/new")

    render_hook(view, "select_user", %{"id" => user.uuid})
    render_hook(view, "select_subscription_type", %{"subscription_type_uuid" => type.uuid})
    render_hook(view, "toggle_trial", %{"enable" => "true"})
    view
  end

  defp type_days(view, days), do: render_hook(view, "update_trial_days", %{"days" => days})

  defp subscriptions, do: Repo.all(Subscription)

  describe "the new subscription form" do
    test "says at the field which days it takes, and creates nothing",
         %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())

      for days <- ["366", "0", "-5", "1.5"] do
        assert type_days(view, days) =~ "Enter a whole number of days from 1 to 365"
        render_hook(view, "save", %{})

        assert has_element?(view, ~s|#{@input}.input-error[value="#{days}"]|)
        assert subscriptions() == []
      end
    end

    test "shows no trial in the summary while the days are refused", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())

      for days <- ["", "0", "366"] do
        type_days(view, days)
        refute has_element?(view, ".badge-info", "days")
        refute has_element?(view, ".badge-info", "Trialing")
      end

      type_days(view, "7")
      assert has_element?(view, ".badge-info", "7 days")
      assert has_element?(view, ".badge-info", "Trialing")
    end

    test "creates and charges as before with the trial not ticked", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())
      type_days(view, "0")

      html = render_hook(view, "toggle_trial", %{"enable" => "false"})

      refute html =~ "Enter a whole number of days"
      assert html =~ "The first period is charged when you create"
    end

    # A browser sends "" for text a number input cannot read: with the trial ticked
    # that must not become "no trial", which charges the card at once.
    test "takes no empty field while the trial is ticked", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())

      assert render(view) =~ "Enter a whole number of days from 1 to 365"
      render_hook(view, "save", %{})
      assert subscriptions() == []

      type_days(view, "14")
      assert type_days(view, "") =~ "Enter a whole number of days from 1 to 365"
      render_hook(view, "save", %{})
      assert subscriptions() == []
    end

    test "reads days with spaces around them as it saves them", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())

      assert type_days(view, " 7 ") =~ "The first charge comes when the trial ends."
      assert has_element?(view, ~s|#{@input}[min="1"]|)
      render_hook(view, "save", %{})

      assert [%{status: "trialing"}] = subscriptions()
    end

    test "creates with days inside the limit", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())

      refute type_days(view, "365") =~ "Enter a whole number of days"
      render_hook(view, "save", %{})

      assert [%{status: "trialing"}] = subscriptions()
    end

    test "takes the days a type stored over the limit gives", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!(730))

      refute render(view) =~ "Enter a whole number of days"
      assert type_days(view, "731") =~ "Enter a whole number of days from 1 to 730"

      type_days(view, "730")
      render_hook(view, "save", %{})

      assert [%{status: "trialing"}] = subscriptions()
    end

    # A click on the input's arrows types no key: leaving the field sends what it shows.
    test "takes what the field shows when it is left", %{conn: conn, user: user} do
      view = form_with_trial(conn, user, type!())

      assert view
             |> element(~s|#{@input}[phx-blur="update_trial_days"]|)
             |> render_blur(%{"value" => "400"}) =~ "Enter a whole number of days from 1 to 365"
    end
  end
end
