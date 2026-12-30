# PR #93: Fix saves leaving an order, a plan or a profile with values nobody picked

**Author:** timujinne (outside contributor)
**Reviewed head:** `ea4d9ce`, still open; read against `main` at `480f7a5` (its first four
commits are #91, already merged)
**Verdict:** good to merge. No bugs found, no fixes made.

## What was checked

- **Base figures.** `keep_base_figures/2` runs on the locked row and only when the total or
  the currency really changes; the same amount written another way is no change. It
  divides by the order's own rate, which is the direction and the rounding ecommerce
  uses when it freezes `base_total` at checkout.
- **A caller that names any base figure** keeps full control, so an importer is not
  overruled.
- **Currency codes.** The format is checked on a change only, so a stored odd code stays
  editable. `Currency` still upper-cases after the check.
- **The forms take only what they offer**, and the stored value is always offered.
- **Country.** A blank is stored as none by the admin and refused for the customer, except
  on a profile that already has none.
- **The other user of the shared fields.** Ecommerce's checkout renders
  `billing_profile_fields/1` over an empty `%BillingProfile{}`, whose default is `EE`. The
  new option rule would add that code to a list without it, but checkout passes the whole
  country list and handles a blank country itself, so nothing changes there.

## Findings

### NITPICK: a shorter country list would gain `EE`

`country_options/2` cannot tell a stored country from the schema's default. A future
caller that passes a limited list (only the countries it ships to, say) with a new
profile would see `EE` added to it. No caller does today.

### NITPICK: an over-long line in the `update_order/2` doc

Reads fine; not worth holding the PR.

### Behaviour change to name in the CHANGELOG

`update_order/2` now rewrites `exchange_rate` and `base_total`, to `nil` where they are
unknown, and a code such as `12€` is a changeset error for orders, subscription types and
currencies.

## Merging

Conflicts with #94 in all seven translation files, whichever goes second: this PR adds
"Select a billing profile..." right where #94 changes a source reference. Keep the new
entry and #94's reference line.

## Verification

Merged with #92 and #94 in a scratch copy: 2,570 tests, 0 failures, none excluded.
`mix precommit` on that copy: passes. Not checked in a browser here.
