defmodule PhoenixKitBilling.Web.BillingProfileCountryTest do
  @moduledoc """
  The country of a billing profile sets the tax of new orders, so a save of
  something else must not change it: a select whose options lack the stored code
  submits another one, and a blank one used to be stored as "EE".
  """

  use PhoenixKitBilling.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.BillingProfile
  alias PhoenixKitBilling.Test.Repo

  import Ecto.Query

  @forms %{
    admin: {"/en/admin/billing/profiles", "form[phx-submit='save']"},
    customer: {"/en/dashboard/billing-profiles", "#user-billing-profile-form"}
  }
  @select "select#billing-profile-country"

  setup %{conn: conn} do
    Settings.update_setting("billing_enabled", "true")
    user = fixture_user()
    scope = fake_scope(user_uuid: user.uuid, email: user.email)
    {:ok, conn: put_test_scope(conn, scope), user: user}
  end

  defp profile_with(user, country) do
    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace",
        "country" => "DE"
      })

    BillingProfile
    |> where([p], p.uuid == ^profile.uuid)
    |> Repo.update_all(set: [country: country])

    profile
  end

  defp edit(conn, which, profile) do
    {base, form} = @forms[which]
    {:ok, view, _html} = live(conn, "#{base}/#{profile.uuid}/edit")
    {view, form}
  end

  # The test client sends what a browser would for the country: the selected
  # option, else the first one.
  defp rename({view, form}, params \\ %{}) do
    params = Map.merge(%{"first_name" => "Eve"}, params)
    view |> form(form, %{"billing_profile" => params}) |> render_submit()
  end

  defp stored(profile), do: Billing.get_billing_profile(profile.uuid)

  for which <- [:admin, :customer] do
    describe "the #{which} form" do
      for country <- [nil, "XX", "ee", "DE"] do
        test "keeps the country #{inspect(country)} through a save of the name",
             %{conn: conn, user: user} do
          profile = profile_with(user, unquote(country))

          conn |> edit(unquote(which), profile) |> rename()

          assert %{first_name: "Eve", country: unquote(country)} = stored(profile)
        end
      end

      # The forms send phx-change, so a save comes after at least one of those.
      test "keeps no country while the form is filled in", %{conn: conn, user: user} do
        profile = profile_with(user, nil)
        {view, form} = edit(conn, unquote(which), profile)

        view |> form(form, %{"billing_profile" => %{"first_name" => "Eve"}}) |> render_change()

        refute has_element?(view, "#{@select} option[value='EE'][selected]")
        rename({view, form})
        assert stored(profile).country == nil
      end

      test "shows a country the list lacks, selected", %{conn: conn, user: user} do
        profile = profile_with(user, "XX")

        {view, _form} = edit(conn, unquote(which), profile)

        assert has_element?(view, "#{@select} option[value='XX'][selected]", "XX")
      end

      test "keeps offering the stored code after another is tried", %{conn: conn, user: user} do
        profile = profile_with(user, "XX")
        {view, form} = edit(conn, unquote(which), profile)

        view |> form(form, %{"billing_profile" => %{"country" => "EE"}}) |> render_change()

        assert has_element?(view, "#{@select} option[value='XX']")
      end

      test "takes another country", %{conn: conn, user: user} do
        profile = profile_with(user, "XX")

        conn |> edit(unquote(which), profile) |> rename(%{"country" => "EE"})

        assert stored(profile).country == "EE"
      end
    end
  end

  test "the admin form takes the country off", %{conn: conn, user: user} do
    profile = profile_with(user, "DE")

    conn |> edit(:admin, profile) |> rename(%{"country" => ""})

    assert stored(profile).country == nil
  end

  # A shop may charge no tax to a buyer with no country, so the customer's form
  # takes none away and adds no profile without one - however it is sent.
  @no_country ~s(can&#39;t be blank)

  defp save_event(view, params) do
    params = Map.merge(%{"first_name" => "Eve", "last_name" => "Ng"}, params)
    render_hook(view, "save", %{"billing_profile" => params})
  end

  for country <- ["DE", "XX"] do
    test "the customer cannot take the country #{country} off", %{conn: conn, user: user} do
      profile = profile_with(user, unquote(country))

      html = conn |> edit(:customer, profile) |> rename(%{"country" => ""})

      assert html =~ @no_country
      assert %{first_name: "Ada", country: unquote(country)} = stored(profile)
    end
  end

  for {label, sent} <- [
        {"an empty country", %{"country" => ""}},
        {"a country of spaces", %{"country" => "   "}},
        {"a null country", %{"country" => nil}}
      ] do
    test "an event with #{label} takes nothing off", %{conn: conn, user: user} do
      profile = profile_with(user, "DE")
      {view, _form} = edit(conn, :customer, profile)

      assert save_event(view, unquote(Macro.escape(sent))) =~ @no_country
      assert %{first_name: "Ada", country: "DE"} = stored(profile)
    end

    test "an event with #{label} adds no profile", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/en/dashboard/billing-profiles/new")

      assert save_event(view, unquote(Macro.escape(sent))) =~ @no_country
      assert Billing.list_user_billing_profiles(user.uuid) == []
    end
  end

  # The schema's default would fill it in, and nobody picked that.
  test "an event that says nothing of the country adds no profile", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, "/en/dashboard/billing-profiles/new")

    save_event(view, %{})

    assert Billing.list_user_billing_profiles(user.uuid) == []
  end

  test "an event that says nothing of the country keeps the stored one", %{conn: conn, user: user} do
    profile = profile_with(user, "DE")
    {view, _form} = edit(conn, :customer, profile)

    save_event(view, %{})

    assert %{first_name: "Eve", country: "DE"} = stored(profile)
  end

  test "the customer cannot add a profile with no country picked", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, "/en/dashboard/billing-profiles/new")

    html = rename({view, "#user-billing-profile-form"}, %{"last_name" => "Ng", "country" => ""})

    assert html =~ @no_country
    assert Billing.list_user_billing_profiles(user.uuid) == []
  end

  test "a caller that says nothing about the country gets the default", %{user: user} do
    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Ada",
        "last_name" => "Lovelace"
      })

    assert profile.country == "EE"
  end
end
