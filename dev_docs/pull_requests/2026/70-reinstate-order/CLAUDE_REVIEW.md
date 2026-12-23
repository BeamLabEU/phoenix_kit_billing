# PR #70 review (Claude)

**PR:** `reinstate_order/3` · **Author:** timujinne · **State:** merged (`d20d843`), released in 0.29.0 · **Reviewed:** 2026-12-23

Read on current `main`, after the Codex fix (the whole stored order is locked and returned).

## Findings

### BUG - MEDIUM: the other transitions still trusted the caller's buyer (fixed)

The Codex review found that a stale struct sent a reinstated order to its previous
buyer. `reinstate_order/3` was fixed, but `confirm_order/1`, `mark_order_paid/2`,
`mark_order_refunded/1` and `cancel_order/3` go through `transition_order/3`, whose
locked read (`order_row/1`) left `user_uuid` out. With a struct read before a buyer
change, they returned the previous buyer and broadcast the order on that user's
topic; the new buyer heard nothing. The stored row was never wrong.

The locked read now includes `user_uuid`, and a loaded `user` is reloaded when the
buyer differs. Test: "a transition goes to the stored buyer, not the one in the
struct" in `stale_struct_guards_test.exs`; it fails without the fix.

PR #78 makes this easier to hit, since it lets the buyer change in any status.

## Checked, fine

- The decision is made on the locked row; trashed, missing and non-cancelled orders are refused as values.
- `settle_reinstated_order/1` reads the paid invoice without locking it. That is safe: a payment reads the order's status under the order lock, so one of the two sees the other.
- The trail is written after `bump_revision/1`, so it is not replaced by the stored one.
