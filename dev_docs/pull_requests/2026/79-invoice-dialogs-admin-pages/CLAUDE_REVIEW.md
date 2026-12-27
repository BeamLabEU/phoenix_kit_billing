# PR #79 review (Claude)

**PR:** Fix the invoice dialogs and flashes, dashboard revenue by currency, and the billing admin pages · **Author:** mdon · **State:** open when reviewed · **Head:** `f89232cd` · **Reviewed:** 2026-12-27

Readable flashes, the refund maximum and the void dialog's checkout note, customer
emails without admin-only links, revenue per currency, and fixes across the settings,
order, subscription and list pages.

**Verdict:** ready to merge. Nothing below blocks it.

## Findings

### IMPROVEMENT - MEDIUM: money received on a part-paid invoice is in no dashboard figure (not fixed)

Paid revenue sums `paid_amount` over `paid` invoices only; pending revenue is
`total - paid_amount` over `sent` and `overdue` ones. The part already received on an
open invoice is in neither. The `@doc` describes exactly that, so it is a decision, not
a slip. Counting `paid_amount` whatever the status would close it, but the tile also says
"N paid invoices", so the wording has to change with it. Left to the author.

### NITPICK: comments separated from what they describe (fix prepared, lands after the merge)

- `web/settings.ex`: the note on why the tax rate is range-checked now heads
  `@prefix_params`, not `normalize_tax_rate/1`.
- `web/index.ex`: `other_currencies/2` sits between `assign_capabilities/1` and its comment.

## Checked, fine

- `:has_active_subscriptions` is what `delete_subscription_type/1` returns; the page
  matched only `:has_subscriptions` before.
- `cancel_subscription/1` from the form does end a trial at its end, as the new confirm says.
- An edited order keeps its stored tax rate: the "no tax while tax is off" rule in
  `get_country_tax_info/1` prices new orders only.
- `?user_uuid=` with a malformed value: core's `Auth.get_user/1` answers `nil`.
- The email templates drop the button and the text line for an empty link.
- Every "Clear Filters" button has a handler on its page.

## Merging with #80

The code merges cleanly. The seven gettext files conflict (`git merge` on both heads;
the PR says they do not). A union of the two catalogs has 1096 messages, no message
translated two ways, and passes `pot_drift_test.exs`.

## Checks

Both PRs merged onto `main` with core 3.14.1 from Hex: 2010 tests, 0 failures, none excluded.
