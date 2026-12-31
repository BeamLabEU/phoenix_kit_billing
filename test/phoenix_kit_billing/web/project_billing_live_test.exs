defmodule PhoenixKitBilling.Web.ProjectBillingLiveTest do
  @moduledoc """
  The "Customer billing" tab is embedded by the projects hub, so its language comes
  from the hub's session (`"locale"`, a dialect or a base code) and from nowhere else.
  """

  use PhoenixKitBilling.LiveCase

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Test.Repo
  alias PhoenixKitBilling.Web.ProjectBillingLive

  setup do
    user = fixture_user()

    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        type: "individual",
        first_name: "Ada",
        last_name: "Byron",
        country: "EE"
      })

    {:ok, invoice} =
      Billing.create_invoice(user.uuid, %{
        currency: "EUR",
        subtotal: Decimal.new("10.00"),
        total: Decimal.new("10.00"),
        line_items: []
      })

    invoice
    |> Ecto.Changeset.change(inserted_at: ~U[2026-05-03 10:00:00Z])
    |> Repo.update!()

    %{session: %{"config" => %{"billing_profile_uuid" => profile.uuid}}}
  end

  defp html(conn, session, locale) do
    {:ok, _view, html} =
      live_isolated(conn, ProjectBillingLive, session: Map.put(session, "locale", locale))

    html
  end

  test "is in English without a locale", %{conn: conn, session: session} do
    {:ok, _view, html} = live_isolated(conn, ProjectBillingLive, session: session)
    assert html =~ "May 3, 2026"
  end

  for locale <- ["ru", "ru-RU"] do
    test "shows its texts and its dates in the hub's language (#{locale})",
         %{conn: conn, session: session} do
      html = html(conn, session, unquote(locale))

      ru = fn backend, fun -> Gettext.with_locale(backend, "ru", fun) end

      month =
        ru.(PhoenixKitWeb.Gettext, fn ->
          PhoenixKit.Utils.Date.strftime(~D[2026-05-03], "%b %-d, %Y")
        end)

      refute month == "May 3, 2026"
      assert html =~ month
      assert html =~ ru.(PhoenixKitBilling.Gettext, fn -> open_in_billing() end)
      refute html =~ "Open in Billing"
    end
  end

  defp open_in_billing,
    do: Gettext.gettext(PhoenixKitBilling.Gettext, "Open in Billing")
end
