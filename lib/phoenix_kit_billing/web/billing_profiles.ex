defmodule PhoenixKitBilling.Web.BillingProfiles do
  @moduledoc """
  Billing profiles list LiveView for the billing module.

  Provides billing profile management interface.
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  import PhoenixKitWeb.Components.Core.UserInfo
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitWeb.Components.Core.Pagination
  import PhoenixKitWeb.Components.Core.TableDefault
  import PhoenixKitWeb.Components.Core.TableRowMenu
  import PhoenixKitWeb.Components.Core.TimeDisplay
  import PhoenixKitWeb.Components.Core.EmptyState

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Events
  alias PhoenixKitBilling.Web.Components.BillingProfileFields
  alias PhoenixKitBilling.Web.ListParams
  alias PhoenixKitBilling.Web.Trail

  @default_per_page 25

  @impl true
  def mount(_params, _session, socket) do
    if Billing.enabled?() do
      # Subscribe to billing profile events for real-time updates
      if connected?(socket), do: Events.subscribe_profiles()

      project_title = Settings.get_project_title()

      socket =
        socket
        |> Trail.billing(gettext("Billing Profiles"))
        |> assign(:project_title, project_title)
        |> assign(:profiles, [])
        |> assign(:total_count, 0)
        |> assign(:loading, true)
        |> assign(:search, "")
        |> assign(:type_filter, "all")
        |> assign(:page, 1)
        |> assign(:per_page, @default_per_page)
        |> assign(:total_pages, 1)

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    socket =
      socket
      |> apply_params(params)
      |> load_profiles()

    {:noreply, socket}
  end

  defp apply_params(socket, params) do
    page = ListParams.page(params["page"])
    search = ListParams.text(params["search"])
    type = ListParams.text(params["type"], "all")

    socket
    |> assign(:page, page)
    |> assign(:search, search)
    |> assign(:type_filter, type)
  end

  defp load_profiles(socket) do
    %{page: page, per_page: per_page, search: search, type_filter: type} = socket.assigns

    opts = [
      page: page,
      per_page: per_page,
      search: search,
      type: if(type == "all", do: nil, else: type),
      preload: [:user]
    ]

    {profiles, total_count} = Billing.list_billing_profiles_with_count(opts)
    last_page = ListParams.last_page(total_count, per_page)

    if page > last_page do
      # The list got shorter, or the address asks past its end.
      load_profiles(assign(socket, :page, last_page))
    else
      socket
      |> assign(:profiles, profiles)
      |> assign(:total_count, total_count)
      |> assign(:total_pages, last_page)
      |> assign(:loading, false)
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    params = ListParams.event_params(params)

    query_params =
      %{
        "search" => params["search"] || socket.assigns.search,
        "type" => params["type"] || socket.assigns.type_filter,
        "page" => "1"
      }
      |> Enum.reject(fn {_k, v} -> v == "" or v == "all" end)
      |> URI.encode_query()

    path =
      if query_params == "",
        do: Routes.path("/admin/billing/profiles"),
        else: Routes.path("/admin/billing/profiles?#{query_params}")

    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("edit_profile", %{"uuid" => uuid}, socket) do
    {:noreply, push_navigate(socket, to: Routes.path("/admin/billing/profiles/#{uuid}/edit"))}
  end

  @impl true
  def handle_event("clear_filters", _params, socket) do
    {:noreply, push_patch(socket, to: Routes.path("/admin/billing/profiles"))}
  end

  @impl true
  def handle_event("page_change", %{"page" => page}, socket) do
    page = ListParams.page(page)

    query_params =
      %{
        "search" => socket.assigns.search,
        "type" => socket.assigns.type_filter,
        "page" => page
      }
      |> Enum.reject(fn {k, v} -> v == "" or v == "all" or (k == "page" and v == 1) end)
      |> URI.encode_query()

    path =
      if query_params == "",
        do: Routes.path("/admin/billing/profiles"),
        else: Routes.path("/admin/billing/profiles?#{query_params}")

    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, socket |> assign(:loading, true) |> load_profiles()}
  end

  # PubSub event handlers for real-time updates
  @impl true
  def handle_info({event, _profile}, socket)
      when event in [:profile_created, :profile_updated, :profile_deleted] do
    {:noreply, load_profiles(socket)}
  end

  # Catch-all for any other messages (ignore them)
  @impl true
  def handle_info(_msg, socket) do
    {:noreply, socket}
  end
end
