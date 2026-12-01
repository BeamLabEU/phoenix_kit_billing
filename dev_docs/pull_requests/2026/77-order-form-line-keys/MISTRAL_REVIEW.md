# PR #77 review (Mistral)

Reviewed `56bb1d0` (merge of `6810c46` onto `a30f9ae`): the admin order form
keeps a stored line's keys when saving, prices a change at the order's own
terms, and takes only the form's own inputs from the client. Files: `web/order_form.ex`,
`web/order_form.html.heex`, the six locales + `.pot`, and
`test/.../order_form_line_keys_test.exs`.

## What I checked

- **Stored-line preservation.** `parse_line_items/1` keeps the whole stored line
  under `:stored`; `build_line_item/1` overlays only the edited text fields and,
  when the quantity/price inputs are unchanged (compared as text, then by value
  in `update_line_amounts/4`), writes the line back with its stored amounts.
  The storefront's line shape (`type`, `sku`, `catalogue_item_uuid`,
  `selected_specs`, `requires_shipping`, `price_unit`, `price_on_request`,
  `taxable`, `base_unit_price`) was cross-checked against
  `PhoenixKitEcommerce.build_product_line_item/1` in the sibling checkout —
  the form's assumptions match what checkout writes.
- **Pricing on a change.** The local `calculate_totals/3` excludes
  `"type" => "shipping"` lines from the subtotal and the tax base and apportions
  the discount to the taxed share (multiply before divide). This matches the
  cart's own math in `PhoenixKitEcommerce` (`taxable_base/3`, total =
  subtotal + shipping + tax - discount), which is what produced the stored
  orders — unlike `Order.calculate_totals/3`, which taxes shipping too and is
  now used only by subscription pricing (no shipping lines there).
- **Legacy rate inference.** `stored_tax_rate/2` reads the rate back from the
  stored tax and taxable base only when the stored rate is 0 and the tax is
  positive, rounded to the column's 4 places (`numeric(5,4)`); with no taxable
  goods or more tax than goods the save is refused with a flash instead of
  pricing at 0. Verified against the changeset and `update_order/2`'s locked-row
  re-checks.
- **Save input whitelist.** `@form_params` (`currency status notes
  internal_notes`) is `Map.take`n from the client; customer/profile come from
  assigns; amounts are computed here. A forged `line_items`/`total`/`metadata`/
  `billing_snapshot` etc. is dropped — pinned by the "cannot be set by the
  client" tests. New orders drop `status` (the select is disabled anyway), so
  `create_order/1` starts at the schema default `draft`.
- **Catalogue lines** (`type "product"` + binary `catalogue_item_uuid`) are
  `readonly` in the template and ignored in both the blur handler and the
  submit overlay; a price change clears `price_on_request`/`pay_on_delivery`.
- **Row ids.** `add_line_item` takes max(id)+1, so a row added after a removal
  cannot share an id with a kept row; `remove_line_item`/`update_line_item`
  compare ids as text and ignore unknown ones.
- **Gettext.** The 3 new msgids are in `default.pot` and all six locales with
  real translations, no fuzzy entries (pot-drift test passes).

## Findings

- **BUG - HIGH (fixed here)** — the `save` event crashed the LiveView on a
  forged submit that was not the form's shape: no `"order"` key raised
  `FunctionClauseError`, and a non-map `"order"` (`"forged"`, `nil`, a list)
  raised `BadMapError` in `Map.take/2` — the `rescue` in `save_order/2` never
  runs because the raise happens in `handle_event/3` before it. An unhandled
  event kills the LiveView process and drops the admin's open form.
- **BUG - MEDIUM (fixed here)** — a map/list value in a field the form edits
  (`currency`, `status`, `notes`, `internal_notes`) survived `Map.take/2`, was
  rejected by the changeset, and then crashed the re-render
  (`Phoenix.HTML.Safe` not implemented for Map in the select/textarea). The
  taken fields are now filtered to binaries — the form's inputs are all text
  and select fields, so its real values are always strings.
- **BUG - MEDIUM (fixed here)** — `select_user`/`select_billing_profile`
  accepted a non-binary uuid into the assigns, and `to_string/1` on it in the
  template crashed the re-render; worse, saving afterwards wrote the coerced
  `nil` over the order's customer. Both selects now only match binary values
  and have a no-op catch-all, so a forged event changes nothing.
- No BUGs in the pricing/preservation logic itself: quoted line totals, numeric
  stored amounts (`1.5`/`99`/`148.5`), comma decimals, fractional stored
  quantities, discounts larger than the goods, below-zero totals, and the
  open-invoice refusal (`:order_amount_invoiced` via `ensure_amount_not_invoiced/1`
  on the locked row) all behave as the tests pin them.

## Fixes applied

- `handle_event("save", ...)` now guards `when is_map(order_params)` and has a
  catch-all `handle_event("save", _params, socket)` no-op; the taken order
  fields are filtered with `Map.filter(fn {_k, v} -> is_binary(v) end)`.
- `select_user` and both `select_billing_profile` clauses guard
  `when is_binary(...)`; each gained a no-op catch-all clause.
- Regression tests in `order_form_line_keys_test.exs` (43 tests total, was 36):
  a "forged save that is not the form's shape" describe (no order map, string /
  nil / list order, map-valued edited fields) and a "forged select event"
  describe (map uuid, missing key) — each asserts the page renders and the
  stored order is untouched.

## Verification

- `mix test test/phoenix_kit_billing/web/order_form_line_keys_test.exs`: 43
  tests, 0 failures.
- Full `mix test`: 1,862 tests, 0 failures (integration included —
  `phoenix_kit_billing_test` up).
- `mix precommit`: clean — compile `--warnings-as-errors`, format, credo
  `--strict`, dialyzer (3 known skips from `.dialyzer_ignore.exs`, 0
  unnecessary), `deps.unlock --check-unused`, `hex.audit`.
