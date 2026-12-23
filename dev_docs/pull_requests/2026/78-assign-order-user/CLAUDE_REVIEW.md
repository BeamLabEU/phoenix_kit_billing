# PR #78 review (Claude)

**PR:** Give an order to a user after it was placed · **Author:** timujinne · **State:** open when reviewed, merged 2026-12-23 (`a907059`) · **Head:** `6c6e309` · **Reviewed:** 2026-12-23

`assign_order_user/3` gives an order without a user to one in any status, with its
userless invoices and their userless transactions; the admin order page gets
*Assign to user*.

**Verdict:** ready to merge. Nothing below blocks it.

## Findings

### BUG - MEDIUM: later status changes from an older struct missed the new buyer (fixed on `main`)

The four status transitions took `user_uuid` from the caller's struct. After an
assignment, a caller holding the order from before it would confirm, pay, refund or
cancel it, get an order without a user back, and broadcast nothing to the new user's
topic. The bug is older than this PR, which only makes it easier to hit, so it is
fixed on `main` with a test; see the review of #70. The fix applies cleanly on top of this PR.

### NITPICK: an invoice moved away in the last moment could still be given (fixed after the merge)

`lock_later_invoices/2` reads the later invoices' uuids, then locks them by uuid
alone. An invoice linked to the order after the first lock and moved to another
order between those two statements would still get this user. The
window is two statements wide and needs two edits of one draft. The locking query now
also asks for the order, so such a call returns `:invoices_busy`. There is no test for
it: nothing can be made to run between the two statements.

### NITPICK: the picker's minimum length counts bytes (fixed after the merge)

`byte_size(term) >= 2` lets one Cyrillic or accented letter search, while one Latin
letter does not. It now uses `String.length/1`, with a test.

### NITPICK: German "Clear" is "Löschen" (fixed after the merge)

That is the catalog's word for "Delete". It is now "Leeren".

## Checked, fine

- **Locks.** Invoices by uuid, then the order, is the order that paying and refunding use. `FOR UPDATE` on the order waits out an invoice insert, and a later invoice is never waited for.
- **Stale invoice structs.** Payments and refunds re-read the whole invoice under its lock, so a transaction recorded after an assignment gets the new user.
- **Order write.** The revision moves once, billing's own metadata keys survive the merge, and the savepoint keeps a caller's transaction usable.
- **Admin events.** Search, pick and assign each re-check `manage_orders`; malformed events are ignored.
- **Order form.** An untouched user is left out of the save, so a form opened before an assignment does not undo it.

## Validation

The PR was merged onto `main` (core 3.13.0) in a scratch worktree, without conflicts,
with the fix above applied: 1917 tests, 0 failures, database tests included. Format,
`compile --warnings-as-errors`, `credo --strict` and dialyzer are clean.
