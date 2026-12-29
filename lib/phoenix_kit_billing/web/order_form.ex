defmodule PhoenixKitBilling.Web.OrderForm do
  @moduledoc """
  Order form LiveView for creating and editing orders.

  The form edits the name, description, quantity and unit price of a line, and
  the line total follows from the last two. Whatever else a stored line carries
  (type, item identity, chosen options, tax and shipping flags) was written by
  the code that placed the order and is read by other modules, so saving writes
  it back, and a line whose inputs did not change is written back as it is. A
  new unit price turns off `price_on_request` and `pay_on_delivery`, which say
  the line has no amount to show. A line sold from the catalogue cannot be
  renamed: it would still be that item.

  Editing line text preserves the stored order totals and quoted line amounts.
  Changes to quantities, prices or the set of lines trigger repricing at the
  order's own tax rate and discount. An order that carries tax with a rate of 0 has
  its rate read from the stored amounts; where they give none, its lines cannot
  be changed here.

  Of the order's own fields the save takes from the client only those the form
  has an input for: currency, status and the two kinds of notes.

  The currency select offers the enabled currencies and the one the order is
  already in (see `PhoenixKitBilling.Web.CurrencySelect`).
  """

  use Phoenix.LiveView
  use Gettext, backend: PhoenixKitBilling.Gettext
  import PhoenixKitWeb.Components.Core.AdminPageHeader
  alias PhoenixKitBilling.Web.Authz
  import PhoenixKitWeb.Components.Core.DecimalInput
  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitWeb.Components.Core.Select
  import PhoenixKitWeb.Components.Core.Textarea

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Utils.CountryData
  alias PhoenixKit.Utils.Number
  alias PhoenixKit.Utils.Routes
  alias PhoenixKit.Utils.UUID
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Activity
  alias PhoenixKitBilling.Currency
  alias PhoenixKitBilling.Errors
  alias PhoenixKitBilling.Order
  alias PhoenixKitBilling.Paths
  alias PhoenixKitBilling.TaxRate
  alias PhoenixKitBilling.Web.CurrencySelect
  alias PhoenixKitBilling.Web.SelectOptions
  alias PhoenixKitBilling.Web.Trail

  @input_names %{name: "name", description: "desc", quantity: "qty", unit_price: "price"}
  @editable_line_fields ~w(name description quantity unit_price)
  @no_amount_flags ~w(price_on_request pay_on_delivery)
  # The order inputs taken from the client. The customer and the billing profile
  # come from the assigns, and the amounts are worked out here.
  @form_params ~w(currency status notes internal_notes)

  @impl true
  def mount(params, session, socket) do
    # No tab names this page, so core's route gate admits any "billing"
    # holder; the page itself checks the capability its records need.
    Authz.authorize_mount(socket, :manage_orders, fn -> do_mount(params, session, socket) end)
  end

  defp do_mount(_params, _session, socket) do
    if Billing.enabled?() do
      # Per phoenix-thinking iron law: no DB in mount (called twice on
      # dead + live render). Defer all reads to handle_params.
      {:ok,
       socket
       |> assign(:project_title, nil)
       |> assign(:users, [])
       |> assign(:currencies, [])
       |> assign(:currency_options, [])
       # No DB in mount (see above), so no real currency to offer yet —
       # `nil`, not a currency literal (§3.3). `handle_params/3` sets the
       # real base currency before `load_order/2` ever reads this assign,
       # so no changeset is ever built against this placeholder.
       |> assign(:default_currency, nil)
       |> assign(:billing_profiles, [])
       |> assign(:order, nil)
       |> assign(:shown_currency, nil)
       |> assign(:form, nil)
       |> assign(:line_items, [])
       |> assign(:selected_user_uuid, nil)
       |> assign(:selected_billing_profile_uuid, nil)
       |> assign(:country_tax_rate, nil)
       |> assign(:country_name, nil)
       |> assign(:country_vat_percent, nil)
       |> assign(:tax_rate_unreadable?, false)}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: Routes.path("/admin"))}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    project_title = Settings.get_project_title()
    %{users: users} = Auth.list_users_paginated(page_size: 100)
    currencies = Billing.list_currencies(enabled: true)
    # §3.3: base = is_default row (billing_default_currency is no longer read)
    default_currency = (Billing.get_base_currency() || %{code: nil}).code

    socket =
      socket
      |> assign(:project_title, project_title)
      |> assign(:users, users)
      |> assign(:currencies, currencies)
      |> assign(:default_currency, default_currency)
      |> load_order(params["id"])
      |> include_selected_user()
      |> assign_currency_options()

    {:noreply, socket}
  end

  # The select lists the 100 newest users; the one already chosen is always
  # among the options, however old the account.
  defp include_selected_user(socket) do
    uuid = socket.assigns[:selected_user_uuid]
    users = socket.assigns.users

    with uuid when is_binary(uuid) <- uuid && to_string(uuid),
         false <- Enum.any?(users, &(to_string(&1.uuid) == uuid)),
         %{} = user <- Auth.get_user(uuid) do
      assign(socket, :users, [user | users])
    else
      _ -> socket
    end
  end

  # The order's own currency as the form last showed it from the database, not a
  # value that was submitted.
  defp assign_currency_options(socket) do
    options = Enum.map(socket.assigns.currencies, &currency_option/1)

    kept =
      case socket.assigns.shown_currency do
        code when is_binary(code) -> own_currency_option(code)
        _ -> nil
      end

    assign(socket, :currency_options, CurrencySelect.keep(options, kept))
  end

  # A currency that was disabled since keeps its name; one with no row any more
  # has only its code.
  defp own_currency_option(code) do
    case Billing.get_currency_by_code(code) do
      %Currency{code: ^code} = currency -> {elem(currency_option(currency), 0), code}
      _ -> {code, code}
    end
  end

  defp currency_option(currency), do: {"#{currency.code} - #{currency.name}", currency.code}

  defp load_order(socket, nil) do
    # New order
    changeset =
      Billing.change_order(%Billing.Order{
        currency: socket.assigns.default_currency,
        line_items: [%{"name" => "", "quantity" => 1, "unit_price" => "0.00", "total" => "0.00"}]
      })

    socket
    |> assign(:tax_rate_unreadable?, TaxRate.configured() == :error)
    |> Trail.billing(gettext("New order"), [Trail.orders()])
    |> assign(:order, nil)
    |> assign(:shown_currency, nil)
    |> assign(:form, to_form(changeset))
    |> assign(:line_items, [%{id: 0, name: "", description: "", quantity: 1, unit_price: "0.00"}])
    |> assign(:selected_user_uuid, nil)
    |> assign(:selected_billing_profile_uuid, nil)
    |> assign(:country_tax_rate, nil)
    |> assign(:country_name, nil)
    |> assign(:country_vat_percent, nil)
  end

  defp load_order(socket, id) do
    case Billing.get_order(id, preload: [:billing_profile]) do
      nil ->
        socket
        |> put_flash(:error, gettext("Order not found"))
        |> push_navigate(to: Routes.path("/admin/billing/orders"))

      %Order{trashed_at: %DateTime{}} = order ->
        socket
        |> put_flash(:error, Errors.message(:order_trashed))
        |> push_navigate(to: Paths.order_detail(order.uuid))

      order ->
        changeset = Billing.change_order(order)
        line_items = parse_line_items(order.line_items)

        billing_profiles =
          if order.user_uuid, do: Billing.list_user_billing_profiles(order.user_uuid), else: []

        # Get country tax info from billing profile
        {country_tax_rate, country_name, country_vat_percent} =
          if order.billing_profile do
            get_country_tax_info(order.billing_profile.country)
          else
            {nil, nil, nil}
          end

        socket
        |> Trail.billing(gettext("Edit"), [
          Trail.orders(),
          Trail.crumb(order.order_number, Paths.order_detail(order.uuid))
        ])
        |> assign(:order, order)
        |> assign(:shown_currency, order.currency)
        |> assign(:form, to_form(changeset))
        |> assign(:line_items, line_items)
        |> assign(:selected_user_uuid, order.user_uuid)
        |> assign(:billing_profiles, billing_profiles)
        |> assign(:selected_billing_profile_uuid, order.billing_profile_uuid)
        |> assign(:country_tax_rate, country_tax_rate)
        |> assign(:country_name, country_name)
        |> assign(:country_vat_percent, country_vat_percent)
    end
  end

  defp parse_line_items(nil),
    do: [%{id: 0, name: "", description: "", quantity: 1, unit_price: "0.00"}]

  defp parse_line_items([]),
    do: [%{id: 0, name: "", description: "", quantity: 1, unit_price: "0.00"}]

  defp parse_line_items(items) do
    items
    |> Enum.with_index()
    |> Enum.map(fn {item, idx} ->
      # `stored` is the line as the order has it; a row added in the form has none.
      item |> form_row() |> Map.merge(%{id: idx, stored: item})
    end)
  end

  # What the inputs show for a stored line.
  defp form_row(line) do
    %{
      name: line["name"] || "",
      description: line["description"] || "",
      quantity: line["quantity"] || 1,
      unit_price: line["unit_price"] || "0.00"
    }
  end

  # A line sold from the catalogue is that item: under another name it would
  # still be written off as it.
  defp catalogue_line?(%{stored: %{"type" => "product", "catalogue_item_uuid" => uuid}}),
    do: is_binary(uuid)

  defp catalogue_line?(_item), do: false

  @impl true
  # Only a uuid or the empty option is a value the select can have sent;
  # anything else changes nothing, so a forged event can neither clear the
  # selection and then save it nor reach the profile query, which raises on
  # text that is not a uuid.
  def handle_event("select_user", %{"user_uuid" => user_uuid}, socket)
      when is_binary(user_uuid) do
    if user_uuid == "" or UUID.valid?(user_uuid),
      do: select_user(user_uuid, socket),
      else: {:noreply, socket}
  end

  # Not something the select sends.
  def handle_event("select_user", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event(
        "select_billing_profile",
        %{"order" => %{"billing_profile_uuid" => profile_uuid}},
        socket
      )
      when is_binary(profile_uuid) do
    handle_billing_profile_selection(profile_uuid, socket)
  end

  @impl true
  def handle_event("select_billing_profile", %{"profile_uuid" => profile_uuid}, socket)
      when is_binary(profile_uuid) do
    handle_billing_profile_selection(profile_uuid, socket)
  end

  # Not something the select sends.
  def handle_event("select_billing_profile", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("add_line_item", _params, socket) do
    # One past the highest id, not the row count: after a removal the count is
    # the id of a row that is still there, and the two would be edited as one.
    new_id = Enum.max(Enum.map(socket.assigns.line_items, & &1.id), fn -> -1 end) + 1
    new_item = %{id: new_id, name: "", description: "", quantity: 1, unit_price: "0.00"}
    {:noreply, assign(socket, :line_items, socket.assigns.line_items ++ [new_item])}
  end

  @impl true
  def handle_event("remove_line_item", %{"id" => id}, socket) do
    # Compared as text, as in `update_line_item`.
    items = Enum.reject(socket.assigns.line_items, &(to_string(&1.id) == id))

    items =
      if Enum.empty?(items),
        do: [%{id: 0, name: "", description: "", quantity: 1, unit_price: "0.00"}],
        else: items

    {:noreply, assign(socket, :line_items, items)}
  end

  # No id: not something the button of a row sends.
  def handle_event("remove_line_item", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("update_line_item", %{"id" => id, "field" => field, "value" => value}, socket)
      when field in @editable_line_fields and is_binary(value) do
    field = String.to_existing_atom(field)

    items =
      Enum.map(socket.assigns.line_items, fn item ->
        # Compared as text, so an id that is no row's changes nothing.
        if to_string(item.id) == id and not (field == :name and catalogue_line?(item)) do
          Map.put(item, field, value)
        else
          item
        end
      end)

    {:noreply, assign(socket, :line_items, items)}
  end

  # Not something an input of the form sends.
  def handle_event("update_line_item", _params, socket), do: {:noreply, socket}

  @impl true
  # A new order needs a customer, and the changeset's error for a missing one is
  # on the billing snapshot, a field the form has no input for.
  def handle_event(
        "save",
        %{"order" => order_params},
        %{assigns: %{order: nil, selected_user_uuid: nil}} = socket
      )
      when is_map(order_params) do
    Authz.authorize(socket, :manage_orders, fn ->
      {:noreply, put_flash(socket, :error, gettext("Please select a customer"))}
    end)
  end

  def handle_event("save", %{"order" => order_params} = submitted, socket)
      when is_map(order_params) do
    Authz.authorize(socket, :manage_orders, fn ->
      rows = Enum.map(socket.assigns.line_items, &submitted_row(&1, submitted))

      socket = assign(socket, :line_items, rows)

      case build_lines(Enum.reject(rows, &(&1.name == ""))) do
        {:ok, lines} ->
          fields = if socket.assigns.order, do: @form_params, else: @form_params -- ["status"]

          # The form's own inputs are text and select fields, so the values it
          # sends are strings; a value of another type is not from this form.
          order_params
          |> Map.take(fields)
          |> Map.filter(fn {_field, value} -> is_binary(value) end)
          |> put_user_uuid(socket)
          |> drop_untouched_currency(socket)
          |> Map.put("billing_profile_uuid", socket.assigns.selected_billing_profile_uuid)
          |> save_if_offered(socket, lines)

        :error ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Enter a positive whole quantity and a non-negative unit price.")
           )}
      end
    end)
  end

  # Not something the form sends: no "order" map.
  def handle_event("save", _params, socket), do: {:noreply, socket}

  # Enter can submit before blur. Use the submitted inputs of the rows this
  # socket knows, with the same catalogue-name restriction as the blur handler.
  defp submitted_row(row, params) do
    fields = if catalogue_line?(row), do: Map.delete(@input_names, :name), else: @input_names

    Enum.reduce(fields, row, fn {field, suffix}, acc ->
      case params["line_item_#{row.id}_#{suffix}"] do
        value when is_binary(value) -> Map.put(acc, field, value)
        _ -> acc
      end
    end)
  end

  defp build_lines(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, lines} ->
      case build_line_item(row) do
        {:ok, line} -> {:cont, {:ok, [line | lines]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, lines} -> {:ok, Enum.reverse(lines)}
      :error -> :error
    end
  end

  # Only a currency the form offers is taken: the context checks the format alone.
  defp save_if_offered(params, socket, line_items) do
    code = Map.get(params, "currency", "")

    if code != "" and CurrencySelect.unlisted?(socket.assigns.currency_options, code),
      do: refuse_currency(params, socket),
      else: price_and_save(params, socket, line_items)
  end

  defp refuse_currency(params, socket) do
    changeset =
      (socket.assigns.order || %Order{})
      |> Billing.change_order(params)
      |> Ecto.Changeset.add_error(:currency, "is invalid")
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> after_refusal(params, changeset)
     |> assign(:form, to_form(changeset))}
  end

  defp price_and_save(params, socket, line_items) do
    case put_lines_and_totals(params, socket, line_items) do
      {:ok, params} ->
        save_order(socket, params)

      {:error, :tax_rate_unreadable} ->
        message =
          gettext("The default tax rate in billing settings cannot be read. Nothing was saved.")

        {:noreply, put_flash(socket, :error, message)}

      :error ->
        message =
          gettext(
            "This order has tax but no usable tax rate, so its lines cannot be changed here. Nothing was saved."
          )

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp build_line_item(row) do
    stored = Map.get(row, :stored, %{})
    loaded = form_row(stored)

    text =
      for key <- [:name, :description],
          row[key] != loaded[key] or stored == %{},
          into: %{},
          do: {Atom.to_string(key), row[key]}

    line = Map.merge(stored, text)

    if stored != %{} and to_string(row.quantity) == to_string(loaded.quantity) and
         to_string(row.unit_price) == to_string(loaded.unit_price) do
      {:ok, line}
    else
      update_line_amounts(line, row, loaded, stored == %{})
    end
  end

  defp update_line_amounts(line, row, loaded, new?) do
    with {:ok, quantity} <- Number.parse_decimal(row.quantity),
         :gt <- Decimal.compare(quantity, 0),
         same_quantity = !new? and Decimal.equal?(quantity, parse_decimal(loaded.quantity)),
         true <- same_quantity or Decimal.integer?(quantity),
         {:ok, price} <- Number.parse_decimal(row.unit_price, min: 0) do
      same_price = !new? and Decimal.equal?(price, parse_decimal(loaded.unit_price))

      line =
        if same_quantity, do: line, else: Map.put(line, "quantity", Decimal.to_integer(quantity))

      line =
        if same_price,
          do: line,
          else:
            line
            |> clear_price_flags()
            |> Map.put("unit_price", Decimal.to_string(price, :normal))

      if same_quantity and same_price do
        {:ok, line}
      else
        total = Decimal.mult(quantity, price)
        {:ok, Map.put(line, "total", Decimal.to_string(total, :normal))}
      end
    else
      _ -> :error
    end
  end

  defp put_lines_and_totals(params, %{assigns: %{order: %Order{line_items: lines}}}, lines),
    do: {:ok, params}

  defp put_lines_and_totals(params, %{assigns: %{order: %Order{} = order}} = socket, lines) do
    pricing_fields = fn items -> Enum.map(items || [], &Map.drop(&1, ["name", "description"])) end

    if pricing_fields.(lines) == pricing_fields.(order.line_items),
      do: {:ok, Map.put(params, "line_items", lines)},
      else: reprice(params, socket, lines)
  end

  defp put_lines_and_totals(params, socket, lines), do: reprice(params, socket, lines)

  defp reprice(params, socket, line_items) do
    with {:ok, tax_rate, discount} <- pricing_terms(socket) do
      {subtotal, tax_amount, total} = calculate_totals(line_items, tax_rate, discount)

      {:ok,
       Map.merge(params, %{
         "line_items" => line_items,
         "subtotal" => Decimal.to_string(subtotal),
         "discount_amount" => Decimal.to_string(discount),
         "tax_rate" => Decimal.to_string(tax_rate),
         "tax_amount" => Decimal.to_string(tax_amount),
         "total" => Decimal.to_string(total)
       })}
    end
  end

  # A stored order is priced on its own terms. A new one takes the rate of the
  # billing profile's country, else the configured one, and has no discount.
  defp pricing_terms(%{assigns: %{order: %Order{} = order}}) do
    discount = order.discount_amount || Decimal.new(0)

    with {:ok, tax_rate} <- stored_tax_rate(order, discount),
         do: {:ok, tax_rate, discount}
  end

  defp pricing_terms(%{assigns: %{country_tax_rate: %Decimal{} = rate}}),
    do: {:ok, rate, Decimal.new(0)}

  defp pricing_terms(_socket) do
    case TaxRate.configured() do
      {:ok, rate} -> {:ok, rate, Decimal.new(0)}
      :error -> {:error, :tax_rate_unreadable}
    end
  end

  # The first storefront release stored the tax amount and left the rate at 0, so
  # pricing a change at the stored rate would drop the tax. Such a rate is read
  # back from the stored amounts, to the four places the column holds.
  defp stored_tax_rate(order, discount) do
    rate = order.tax_rate || Decimal.new(0)
    tax = order.tax_amount || Decimal.new(0)

    if Decimal.equal?(rate, 0) and Decimal.compare(tax, 0) == :gt do
      {_subtotal, base} = goods_amounts(order.line_items || [], discount)
      rate_from_amounts(tax, base)
    else
      {:ok, rate}
    end
  end

  # With no taxable goods, or more tax than goods, there is no rate to read.
  defp rate_from_amounts(tax, base) do
    if Decimal.compare(base, 0) == :gt and Decimal.compare(tax, base) != :gt,
      do: {:ok, tax |> Decimal.div(base) |> Decimal.round(4)},
      else: :error
  end

  # Shipping lines are added on top: not in the subtotal, not taxed, not
  # discounted. This is how the storefront prices an order.
  #
  # The discount comes off whole, even where it exceeds the goods, so that
  # subtotal - discount + shipping + tax stays the total.
  defp calculate_totals(line_items, tax_rate, discount) do
    shipping = Enum.filter(line_items, &(&1["type"] == "shipping"))
    {subtotal, taxable_base} = goods_amounts(line_items, discount)
    tax_amount = taxable_base |> Decimal.mult(tax_rate) |> Decimal.round(2)

    total =
      subtotal
      |> Decimal.sub(discount)
      |> Decimal.add(sum_totals(shipping))
      |> Decimal.add(tax_amount)

    {subtotal, tax_amount, total}
  end

  # The goods' subtotal and the amount tax is due on. A line with
  # `"taxable" => false` carries no tax, and the discount is shared between taxed
  # and untaxed goods in proportion, so only the taxed share lowers the tax.
  defp goods_amounts(line_items, discount) do
    goods = Enum.reject(line_items, &(&1["type"] == "shipping"))
    subtotal = sum_totals(goods)
    taxed = goods |> Enum.reject(&(&1["taxable"] == false)) |> sum_totals()

    # Multiplied before dividing, so the division's rounding cannot move a cent.
    taxed_discount =
      if Decimal.equal?(subtotal, 0),
        do: Decimal.new(0),
        else: discount |> Decimal.mult(taxed) |> Decimal.div(subtotal)

    {subtotal, taxed |> Decimal.sub(taxed_discount) |> Decimal.max(0)}
  end

  defp sum_totals(lines),
    do: Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, parse_decimal(&1["total"])))

  # Pages print a label in place of the amount of a line flagged this way, which
  # would hide a price the admin has just entered.
  defp clear_price_flags(line) do
    Map.new(line, fn
      {flag, true} when flag in @no_amount_flags -> {flag, false}
      pair -> pair
    end)
  end

  # The statuses the form can set from the current one (see `Order.changeset/2`):
  # the order's own and the ones ahead of it, never one behind.
  defp status_options(%{status: "pending"}) do
    [{gettext("Pending"), "pending"}, {gettext("Confirmed"), "confirmed"}]
  end

  defp status_options(_order) do
    [
      {gettext("Draft"), "draft"},
      {gettext("Pending"), "pending"},
      {gettext("Confirmed"), "confirmed"}
    ]
  end

  # A stored order keeps its user unless the operator picked another: the form
  # may be from before the order was given to one (`assign_order_user/3`).
  defp put_user_uuid(params, %{assigns: %{order: %{user_uuid: kept}, selected_user_uuid: kept}}),
    do: params

  defp put_user_uuid(params, socket),
    do: Map.put(params, "user_uuid", socket.assigns.selected_user_uuid)

  # The currency the form showed is not one the operator picked: the form may be from
  # before another admin changed it. A new order shows none from the database.
  defp drop_untouched_currency(%{"currency" => shown} = params, %{
         assigns: %{shown_currency: shown}
       }),
       do: Map.delete(params, "currency")

  defp drop_untouched_currency(params, _socket), do: params

  # A refused save shows the order as stored now. A currency the operator did pick is
  # sent from here on, whatever the select goes back to.
  defp after_refusal(socket, %{"currency" => _picked}, _changeset),
    do: assign(socket, :shown_currency, nil)

  defp after_refusal(socket, _params, changeset) do
    socket
    |> assign(:shown_currency, Ecto.Changeset.get_field(changeset, :currency))
    |> assign_currency_options()
  end

  # New amounts were typed under the currency the form shows. When the operator
  # did not pick another, the stored order still has to be in that one.
  defp amounts_currency(%{assigns: %{shown_currency: shown}}, %{"total" => _} = params)
       when is_binary(shown) and not is_map_key(params, "currency"),
       do: [expected_currency: shown]

  defp amounts_currency(_socket, _params), do: []

  # Shows the stored currency and keeps what was typed, so a second save is a choice.
  defp show_changed_currency(socket, params) do
    case Billing.get_order(socket.assigns.order.uuid) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, Errors.message(:not_found))
         |> push_navigate(to: Routes.path("/admin/billing/orders"))}

      stored ->
        changeset = stored |> Billing.change_order(params) |> Map.put(:action, :validate)

        {:noreply,
         socket
         |> after_refusal(params, changeset)
         |> assign(:form, to_form(changeset))
         |> put_flash(:error, Errors.message(:order_currency_changed))}
    end
  end

  defp save_order(socket, params) do
    result =
      if socket.assigns.order do
        Billing.update_order(socket.assigns.order, params, amounts_currency(socket, params))
      else
        Billing.create_order(params)
      end

    case result do
      {:ok, order} ->
        action =
          if socket.assigns.order, do: "billing.order_updated", else: "billing.order_created"

        Activity.log(action,
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "order",
          resource_uuid: order.uuid,
          metadata: %{
            "order_number" => order.order_number,
            "status" => order.status,
            "currency" => order.currency
          }
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Order saved successfully"))
         |> push_navigate(to: Routes.path("/admin/billing/orders/#{order.uuid}"))}

      # The order went away while the form was open.
      {:error, :not_found} ->
        {:noreply,
         socket
         |> put_flash(:error, Errors.message(:not_found))
         |> push_navigate(to: Routes.path("/admin/billing/orders"))}

      {:error, :order_currency_changed} ->
        show_changed_currency(socket, params)

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> flash_total_error(changeset)
         |> after_refusal(params, changeset)
         |> assign(:form, to_form(changeset))}

      # A refusal that is not about a field: an order in the trash, or one that
      # can no longer be edited.
      {:error, reason} ->
        socket =
          if Map.has_key?(params, "currency"),
            do: assign(socket, :shown_currency, nil),
            else: socket

        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  rescue
    e ->
      require Logger
      Logger.error("Order save failed: #{Exception.message(e)}")
      {:noreply, put_flash(socket, :error, gettext("Something went wrong. Please try again."))}
  end

  # The form has no input for the total, so nothing else would say why the order
  # did not save. It goes below zero when the discount exceeds what is left.
  defp flash_total_error(socket, changeset) do
    if Keyword.has_key?(changeset.errors, :total) do
      message =
        gettext(
          "The total would be below zero: the order's discount is larger than what is left on it."
        )

      put_flash(socket, :error, message)
    else
      socket
    end
  end

  defp select_user(user_uuid, socket) do
    user_uuid = if user_uuid == "", do: nil, else: user_uuid
    billing_profiles = if user_uuid, do: Billing.list_user_billing_profiles(user_uuid), else: []

    # Auto-select default profile if available, otherwise select first profile
    default_profile = Enum.find(billing_profiles, & &1.is_default)
    selected_profile = default_profile || List.first(billing_profiles)
    selected_profile_uuid = if selected_profile, do: selected_profile.uuid, else: nil

    # Get country tax info for selected profile
    {country_tax_rate, country_name, country_vat_percent} =
      if selected_profile do
        get_country_tax_info(selected_profile.country)
      else
        {nil, nil, nil}
      end

    {:noreply,
     socket
     |> assign(:selected_user_uuid, user_uuid)
     |> assign(:billing_profiles, billing_profiles)
     |> assign(:selected_billing_profile_uuid, selected_profile_uuid)
     |> assign(:country_tax_rate, country_tax_rate)
     |> assign(:country_name, country_name)
     |> assign(:country_vat_percent, country_vat_percent)}
  end

  # Only one of the customer's own profiles is taken, so any other value (the
  # empty option too) changes nothing: a forged event cannot put another
  # customer's address on the order.
  defp handle_billing_profile_selection(profile_uuid, socket) do
    case Enum.find(socket.assigns.billing_profiles, &(&1.uuid == profile_uuid)) do
      nil ->
        {:noreply, socket}

      profile ->
        {rate, country_name, vat_percent} = get_country_tax_info(profile.country)

        {:noreply,
         socket
         |> assign(:selected_billing_profile_uuid, profile.uuid)
         |> assign(:country_tax_rate, rate)
         |> assign(:country_name, country_name)
         |> assign(:country_vat_percent, vat_percent)}
    end
  end

  # An order can have a customer and no profile: the select then shows none.
  defp unlisted_profile?(profiles, uuid) do
    profiles
    |> Enum.map(&{nil, to_string(&1.uuid)})
    |> SelectOptions.unlisted?(to_string(uuid))
  end

  defp parse_decimal(value) do
    case Number.parse_decimal(value) do
      {:ok, decimal} -> decimal
      {:error, _reason} -> Decimal.new(0)
    end
  end

  defp get_country_tax_info(nil), do: {nil, nil, nil}

  # While tax is off a new order is taxed at nothing, whatever the country
  # (`Billing.tax_rate_for/1`, which subscriptions use, says the same).
  defp get_country_tax_info(country_code) when is_binary(country_code) do
    country_name = CountryData.get_country_name(country_code)

    if Billing.tax_enabled?() do
      tax_rate = Order.get_country_tax_rate(country_code)
      vat_percent = CountryData.get_standard_vat_percent(country_code)
      {tax_rate, country_name, vat_percent}
    else
      {Decimal.new("0"), country_name, nil}
    end
  end

  defp get_country_tax_info(_), do: {nil, nil, nil}
end
