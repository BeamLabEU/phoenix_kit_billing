# Pre-0.31.0 review (Claude)

Scope: everything since the `0.30.0` tag (`0.30.0..e95ca93`), which is PR #77
(`8a36b8b`, `3d0454e`, `6810c46`, merged in `56bb1d0`), the Mistral follow-up
`6804df6`, a doc-link fix in the renewal worker (`1eb225a`) and two lock refreshes
(`a30f9ae`, `e95ca93`: ecto/ecto_sql 3.15, gettext 1.1, phoenix_kit 3.11.0 and
transitive deps). The Codex and Mistral reviews of PR #77 are in this directory.
This review also raises the core floor to 3.11.0, as asked.

## What I checked

- **Line preservation and repricing** (`build_line_item/1`,
  `update_line_amounts/4`, `put_lines_and_totals/3`). The textual fast path
  (`to_string` of the submitted vs stored quantity/price) is only a shortcut: a
  representational difference (a stored float `100.0` that `<.decimal_input>`
  renders as `100`) falls through to the `Decimal.equal?/2` comparison, which
  keeps the line as stored. A legacy fractional quantity survives because
  `Decimal.integer?/1` is skipped when the quantity did not change. The
  `min="0" step="any"` on the quantity input is needed for that: `min="1"` or
  the default step would make the browser refuse to submit a stored `0.5`.
- **Totals.** For a new order the local `calculate_totals/3` gives the same
  result as `Order.calculate_totals/3` (no shipping lines, no discount). For a
  stored order it matches the storefront's pricing: shipping is not taxed or
  discounted, and the discount is split between taxed and untaxed goods.
- **Client input.** `@form_params`, the binary filter, the `is_map` guard and
  the catch-all clauses are in place. The id comparisons are done as text.
  `String.to_existing_atom/1` only ever sees `@editable_line_fields`.
- **The renewal worker doc fix and the lock refreshes.** These are docs and
  dependencies only. `mix.lock` is not shipped.

## Findings

- **BUG - MEDIUM (fixed)**: a forged `select_user` with a string that is not
  a uuid crashed the LiveView. `6804df6` guarded the shape (`is_binary`) but not
  the content. `list_user_billing_profiles/1` interpolated the text into
  `where bp.user_uuid == ^uuid`, which raised `Ecto.Query.CastError`, so the
  admin lost the open form. Now only `""` or a valid uuid
  (`PhoenixKit.Utils.UUID.valid?/1`) reaches the query, and anything else
  changes nothing.
- **IMPROVEMENT - MEDIUM (fixed)**: `select_billing_profile` accepted any
  profile uuid, including a profile of another customer. The context does not
  check that a profile belongs to the order's user, so a forged event put
  another customer's billing address on the order (the snapshot follows the
  profile). The select only offers the customer's own profiles and has no empty
  option, so the handler now accepts exactly those (`socket.assigns.billing_profiles`)
  and ignores anything else. This also drops a database query per selection:
  the country comes from the listed struct.
- **NITPICK (fixed)**: `alias PhoenixKit.Utils.Routes` was declared twice in
  `order_form.ex`.
- **Not changed, on record:**
  - Changing the billing profile of a *stored* order does not change its tax
    rate. The order keeps the rate it was priced at. This is deliberate in
    PR #77 and pinned by a test ("changing the billing profile of a stored order
    does not change its tax rate"). Before #77 a line change repriced at the new
    profile's country rate. Changing the tax treatment of an existing order is
    an accounting decision, so the form leaves it alone.
  - Pre-existing: setting the customer of a stored order to "Select a
    customer..." saves `user_uuid` and `billing_profile_uuid` as `nil`, and
    `maybe_update_billing_snapshot/2` leaves the old snapshot in place, because
    it treats only `""` as "clear". This is not from this release's changes
    and is out of this review's scope.

## Core floor 3.11.0

`mix.exs` now requires `>= 3.11.0 and < 4.0.0`. 3.11.0 is the version already
locked, and the one this package is built and tested against. With that floor
`PhoenixKitWeb.CSP` is always present, so the feature detection around it is
gone:

- `Web.CSP.nonce/1` calls `PhoenixKitWeb.CSP.nonce/1` directly, with no
  `Code.ensure_loaded?/1` or `apply/3`.
- `Web.Routes.public_session_opts/1` always uses core's CSP `live_session` and
  `on_mount`.
- `CoreCompat.runtime_calls/0` lists `PhoenixKitWeb.CSP.nonce/1`,
  `live_session/1` and `on_mount/4`.
- `core_pin_conformance_test.exs` now admits 3.11.0, 3.11.1, 3.12.0 and 3.99.9,
  and rejects 3.5.0, 3.10.0 and 3.10.9. The CSP tests are now unconditional.
- AGENTS.md, README and the `CoreCompat` moduledoc are updated.

The JS keeps its own `data-pkb-*` attributes. Core 3.11 handles
`data-pk-copy`, but it has no print handler, and two mechanisms for two buttons
would buy nothing.

## Verification

- `order_form_line_keys_test.exs` has two new tests: a non-uuid customer, and
  another customer's profile. Both fail without the fix (the first with the
  `CastError`).
- Full `mix test`: 1864 tests, 0 failures, none excluded.
- `mix precommit`: clean. That covers compile `--warnings-as-errors`, format, credo `--strict` (no issues), dialyzer (3 known skips, 0 unnecessary), `deps.unlock --check-unused` and `hex.audit`.
