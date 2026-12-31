defmodule PhoenixKitBilling.Web.SubscriptionDetail do
  @moduledoc """
  Subscription detail LiveView for the billing module.

  Displays complete subscription information and provides management actions.
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  import PhoenixKitWeb.Components.Core.UserInfo
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitWeb.Components.Core.Modal, only: [modal: 1]
  import PhoenixKitWeb.Components.Core.TimeDisplay
  import PhoenixKitWeb.Components.Core.EmptyState
  import PhoenixKitWeb.Components.Core.Badge
  import PhoenixKitBilling.Web.Components.CurrencyDisplay
  import PhoenixKitBilling.Web.Components.SubscriptionHelpers

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.LockWait
  alias PhoenixKitBilling.Subscription
  alias PhoenixKitBilling.Web.Authz
  alias PhoenixKitBilling.Web.InvoiceDetail.Helpers
  alias PhoenixKitBilling.Web.Trail
  alias PhoenixKitBilling.Workers.SubscriptionCharge

  @impl true
  def mount(params, session, socket) do
    # No tab names this page, so core's route gate admits any "billing"
    # holder; the page itself checks the capability its records need.
    Authz.authorize_mount(socket, :manage_subscriptions, fn ->
      do_mount(params, session, socket)
    end)
  end

  defp do_mount(%{"id" => id}, _session, socket) do
    if Billing.enabled?() do
      case Billing.get_subscription(id, preload: [:subscription_type, :payment_method, :user]) do
        nil ->
          {:ok,
           socket
           |> put_flash(:error, gettext("Subscription not found"))
           |> push_navigate(to: Routes.path("/admin/billing/subscriptions"))}

        subscription ->
          project_title = Settings.get_project_title()
          types = Billing.list_subscription_types(active_only: true)

          socket =
            socket
            |> Trail.billing(subscription_name(subscription), [Trail.subscriptions()])
            |> assign(:project_title, project_title)
            |> assign_subscription(subscription)
            |> assign(:subscription_types, types)
            |> assign(:show_change_subscription_type_modal, false)
            |> assign(:selected_new_subscription_type_uuid, nil)

          {:ok, socket}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_now", params, socket) do
    socket = clear_flash(socket)

    Authz.authorize(socket, :manage_subscriptions, fn ->
      gated_event("cancel_now", params, socket)
    end)
  end

  @impl true
  def handle_event("cancel_at_period_end", params, socket) do
    socket = clear_flash(socket)

    Authz.authorize(socket, :manage_subscriptions, fn ->
      gated_event("cancel_at_period_end", params, socket)
    end)
  end

  @impl true
  def handle_event("resume", params, socket) do
    socket = clear_flash(socket)

    Authz.authorize(socket, :manage_subscriptions, fn -> gated_event("resume", params, socket) end)
  end

  @impl true
  def handle_event("pause", params, socket) do
    socket = clear_flash(socket)
    Authz.authorize(socket, :manage_subscriptions, fn -> gated_event("pause", params, socket) end)
  end

  @impl true
  def handle_event("open_change_subscription_type_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_change_subscription_type_modal, true)
     |> assign(:selected_new_subscription_type_uuid, nil)}
  end

  @impl true
  def handle_event("close_change_subscription_type_modal", _params, socket) do
    {:noreply, assign(socket, :show_change_subscription_type_modal, false)}
  end

  @impl true
  def handle_event(
        "select_new_subscription_type",
        %{"subscription_type_uuid" => type_uuid},
        socket
      ) do
    type_uuid = if type_uuid == "", do: nil, else: type_uuid
    {:noreply, assign(socket, :selected_new_subscription_type_uuid, type_uuid)}
  end

  @impl true
  def handle_event("change_subscription_type", params, socket) do
    socket = clear_flash(socket)

    Authz.authorize(socket, :manage_subscriptions, fn ->
      gated_event("change_subscription_type", params, socket)
    end)
  end

  @impl true
  def handle_event("confirm_no_payment", params, socket) do
    socket = clear_flash(socket)

    Authz.authorize(socket, :manage_subscriptions, fn ->
      gated_event("confirm_no_payment", params, socket)
    end)
  end

  # The period's invoice, for the note on a charge that may have gone through.
  defp assign_subscription(socket, subscription) do
    socket
    |> assign(:subscription, subscription)
    |> assign(
      :period_invoice,
      subscription && SubscriptionCharge.current_period_invoice(subscription)
    )
  end

  defp reload_subscription(id) do
    Billing.get_subscription(id, preload: [:subscription_type, :payment_method, :user])
  end

  defp log_subscription(socket, action, subscription, extra \\ %{}) do
    Activity.log(action,
      actor_uuid: Activity.actor_uuid(socket),
      actor_role: Activity.actor_role(socket),
      resource_type: "subscription",
      resource_uuid: subscription.uuid,
      metadata: Map.merge(%{"status" => subscription.status}, extra)
    )
  end

  # A refusal means the page is behind: read the subscription and the types again. The
  # modal stays for another choice or another confirmation, unless this subscription
  # takes none.
  defp after_refused_change(socket, reason) do
    case reload_subscription(socket.assigns.subscription.uuid) do
      nil ->
        push_navigate(socket, to: Routes.path("/admin/billing/subscriptions"))

      subscription ->
        types = Billing.list_subscription_types(active_only: true)
        selected = socket.assigns.selected_new_subscription_type_uuid
        listed? = Enum.any?(types, &(to_string(&1.uuid) == to_string(selected)))

        socket
        |> assign_subscription(subscription)
        |> assign(:subscription_types, types)
        |> assign(:selected_new_subscription_type_uuid, if(listed?, do: selected))
        |> assign(
          :show_change_subscription_type_modal,
          reason != :subscription_not_changeable
        )
    end
  end

  defp cancel_refusal(:subscription_changed), do: Errors.message(:subscription_changed)

  defp cancel_refusal(reason),
    do: gettext("Failed to cancel: %{reason}", reason: Errors.message(reason))

  # A refusal means the page is behind: show what is stored, or leave for the list when
  # the subscription is gone.
  defp refused(socket, message) do
    case reload_subscription(socket.assigns.subscription.uuid) do
      nil ->
        socket
        |> put_flash(:error, gettext("Subscription not found"))
        |> push_navigate(to: Routes.path("/admin/billing/subscriptions"))

      subscription ->
        socket |> assign_subscription(subscription) |> put_flash(:error, message)
    end
  end

  defp retry_checked_charge(socket, invoice) do
    case LockWait.short(fn -> Billing.confirm_no_payment_taken(invoice) end) do
      {:ok, cleared} ->
        log_subscription(
          socket,
          "billing.payment_uncertain_cleared",
          socket.assigns.subscription,
          %{"invoice_uuid" => invoice.uuid}
        )

        Helpers.log_void_on_clearing(socket, invoice, cleared)

        {:noreply,
         socket
         |> assign_subscription(reload_subscription(socket.assigns.subscription.uuid))
         |> put_flash(
           :info,
           Helpers.ending_cleared_message(cleared) || cleared_message(socket.assigns.subscription)
         )}

      # Another charge became uncertain since the page was read: show that one.
      {:error, reason} ->
        {:noreply,
         socket
         |> assign_subscription(reload_subscription(socket.assigns.subscription.uuid))
         |> put_flash(:error, Errors.message(reason))}
    end
  end

  # Helper functions for template

  @doc false
  # Where this page offers a plan change. Asked again of the stored row on confirm.
  def plan_changeable?(%Subscription{status: status, cancel_at_period_end: cancelling}),
    do: status in ["active", "trialing"] and cancelling != true

  def days_until_renewal(%Subscription{current_period_end: nil}), do: nil

  def days_until_renewal(%Subscription{current_period_end: period_end}) do
    Date.diff(DateTime.to_date(period_end), Date.utc_today())
  end

  # Whether the period's charge may still be running, or is still to be asked about:
  # neither paid nor failed yet.
  defp charge_waiting?(nil), do: false

  defp charge_waiting?(invoice) do
    invoice.status != "paid" and
      SubscriptionCharge.charge_in_progress?(PhoenixKitBilling.Invoice.payment_uncertain(invoice))
  end

  def grace_period_remaining(%Subscription{grace_period_end: nil}), do: nil

  def grace_period_remaining(%Subscription{grace_period_end: grace_end}) do
    Date.diff(DateTime.to_date(grace_end), Date.utc_today())
  end

  defp gated_event("cancel_now", _params, socket) do
    opts = [immediately: true, if_unchanged: true]

    case LockWait.short(fn -> Billing.cancel_subscription(socket.assigns.subscription, opts) end) do
      {:ok, subscription} ->
        log_subscription(socket, "billing.subscription_cancelled", subscription, %{
          "immediately" => true
        })

        {:noreply,
         socket
         |> assign_subscription(reload_subscription(subscription.uuid))
         |> put_flash(:info, gettext("Subscription cancelled immediately"))}

      {:error, reason} ->
        {:noreply, refused(socket, cancel_refusal(reason))}
    end
  end

  defp gated_event("cancel_at_period_end", _params, socket) do
    opts = [immediately: false, if_unchanged: true]

    case LockWait.short(fn -> Billing.cancel_subscription(socket.assigns.subscription, opts) end) do
      {:ok, subscription} ->
        log_subscription(socket, "billing.subscription_cancelled", subscription, %{
          "immediately" => false
        })

        {:noreply,
         socket
         |> assign_subscription(reload_subscription(subscription.uuid))
         |> put_flash(:info, gettext("Subscription will cancel at period end"))}

      {:error, reason} ->
        {:noreply, refused(socket, cancel_refusal(reason))}
    end
  end

  # The box is the admin's statement that the provider took no money. The button also
  # asks for the charge again, which a subscription set to cancel does not get: the
  # invoice page clears the flag without it.
  defp gated_event("confirm_no_payment", %{"checked" => "true"}, socket) do
    stored = reload_subscription(socket.assigns.subscription.uuid)

    case socket.assigns.period_invoice do
      %PhoenixKitBilling.Invoice{} = invoice ->
        case stored do
          %{status: "cancelled"} ->
            {:noreply,
             refused(socket, gettext("This subscription has ended: nothing is charged for it."))}

          %{cancel_at_period_end: true} ->
            message =
              gettext("This subscription will cancel at the end of the current billing period.")

            {:noreply, refused(socket, message)}

          _ ->
            retry_checked_charge(socket, invoice)
        end

      nil ->
        {:noreply, socket}
    end
  end

  defp gated_event("confirm_no_payment", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       gettext("Tick the box once you have checked the provider: no payment was taken.")
     )}
  end

  defp gated_event("resume", _params, socket) do
    case LockWait.short(fn -> Billing.resume_subscription(socket.assigns.subscription) end) do
      {:ok, subscription} ->
        log_subscription(socket, "billing.subscription_resumed", subscription)

        {:noreply,
         socket
         |> assign_subscription(reload_subscription(subscription.uuid))
         |> put_flash(:info, gettext("Subscription resumed"))}

      {:error, reason} ->
        message = gettext("Failed to resume: %{reason}", reason: Errors.message(reason))
        {:noreply, refused(socket, message)}
    end
  end

  defp gated_event("pause", _params, socket) do
    case LockWait.short(fn -> Billing.pause_subscription(socket.assigns.subscription) end) do
      {:ok, subscription} ->
        log_subscription(socket, "billing.subscription_paused", subscription)

        {:noreply,
         socket
         |> assign_subscription(reload_subscription(subscription.uuid))
         |> put_flash(:info, gettext("Subscription paused"))}

      {:error, reason} ->
        message = gettext("Failed to pause: %{reason}", reason: Errors.message(reason))
        {:noreply, refused(socket, message)}
    end
  end

  defp gated_event("change_subscription_type", _params, socket) do
    %{subscription: subscription, selected_new_subscription_type_uuid: new_type_uuid} =
      socket.assigns

    if new_type_uuid && to_string(new_type_uuid) != to_string(subscription.subscription_type_uuid) do
      opts = [only_if: &plan_changeable?/1, with_previous: true]

      result =
        with {:ok, offered} <- offered_type(socket.assigns.subscription_types, new_type_uuid) do
          LockWait.short(fn ->
            Billing.change_subscription_type(
              subscription,
              new_type_uuid,
              [offered: offered] ++ opts
            )
          end)
        end

      case result do
        {:ok, updated_subscription, previous} ->
          log_subscription(
            socket,
            "billing.subscription_type_changed",
            updated_subscription,
            plan_change_metadata(previous, updated_subscription)
          )

          {:noreply,
           socket
           |> assign_subscription(reload_subscription(updated_subscription.uuid))
           |> assign(:show_change_subscription_type_modal, false)
           |> put_flash(:info, gettext("Subscription type changed successfully"))}

        {:error, reason} ->
          {:noreply,
           socket
           |> after_refused_change(reason)
           |> put_flash(
             :error,
             gettext("Failed to change subscription type: %{reason}",
               reason: plan_change_error(reason)
             )
           )}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("Please select a different subscription type"))}
    end
  end

  # A retry is queued only for a past-due subscription: say no more than happens.
  defp cleared_message(%Subscription{status: "past_due"}),
    do: gettext("Cleared: the charge is retried now, under the usual dunning rules.")

  defp cleared_message(_subscription),
    do: gettext("Cleared: the invoice can be paid or charged again.")
end
