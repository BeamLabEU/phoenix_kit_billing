defmodule PhoenixKitBilling.Web.PublicLiveSessionTest do
  @moduledoc """
  The public payment page's live_session (`Web.Routes.generate/1`) carries the
  host's CSP nonce into the connected LiveView through core's `PhoenixKitWeb.CSP`.
  """

  use ExUnit.Case, async: true

  alias PhoenixKitBilling.Web.Routes

  @scope_mount {PhoenixKitWeb.Users.Auth, :phoenix_kit_mount_current_scope}

  test "core's CSP session and on_mount are used" do
    opts = Routes.public_session_opts([MyHook])

    assert opts[:session] == {PhoenixKitWeb.CSP, :live_session, []}
    assert opts[:on_mount] == [PhoenixKitWeb.CSP, MyHook, @scope_mount]
  end

  test "the generated routes use those options" do
    quoted = Routes.generate("/") |> Macro.to_string()

    assert quoted =~ "live_session(:phoenix_kit_billing_public"
    assert quoted =~ "phoenix_kit_mount_current_scope"

    assert quoted =~ "session: {PhoenixKitWeb.CSP, :live_session, []}"
  end
end
