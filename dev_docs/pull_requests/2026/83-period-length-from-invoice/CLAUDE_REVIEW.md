# PR #83 review (Claude)

**PR:** Move a subscription's period by the length its invoice was made for · **Author:** timujinne · **State:** open when reviewed, merged 2026-12-28 (`3775e73`) · **Head:** `46e2a0d1` (contains #81 and #82) · **Reviewed:** 2026-12-28

A period's invoice records the billing interval it was made for and the period moves by
that. A type's interval cannot change while a subscription that is not cancelled is on
it, and interval counts and trial lengths have upper bounds.

**Verdict:** ready to merge, after #81 and #82. The finding below is older than this PR
and does not block it.

## Findings

### IMPROVEMENT - MEDIUM: deleting a type does not take the lock this PR adds (older; fixed after the merge in `26dff8c`)

`delete_subscription_type/1` counts the subscriptions that are not cancelled and then
deletes, without a lock or a transaction. A sign-up or a plan change that commits between
the two is not counted. The foreign key is `ON DELETE SET NULL`, so the delete goes
through and leaves a live subscription without a plan. Its next renewal ends in
`:no_plan`: it is never charged, and dunning ends it.

This PR makes the sign-up and the plan change hold the type's row `FOR SHARE`.
`delete_subscription_type/1` now takes it `FOR UPDATE`, in a transaction, before it looks
for subscribers. A type that is already gone is `:subscription_type_not_found` instead of
an `Ecto.StaleEntryError`. `subscription_type_delete_race_test.exs` runs both races on
separate connections; it fails on this PR's head.

## Checked, fine

- Every path to `next_period/3` passes the invoice: a charge just booked, and an invoice
  found paid (by hand or by webhook). Only a free plan passes none.
- `billed_plan/2` cannot raise after a charge: anything but a known interval and a count
  of 1 to 3650 falls back to the type's length, with a warning.
- An invoice made before the deploy records no length and moves by the type's. While one
  is the current period's, only a type of the same interval can be taken.
- Lock order: the subscription, then its type `FOR SHARE`. `update_subscription_type/2`
  takes the type `FOR UPDATE` and only reads subscriptions, so the two cannot deadlock.
- The interval check compares with the stored type, so a stale struct does not get
  round it.
- `create_subscription/2` asks about a surrounding transaction before opening its own,
  and charges after its own has committed. The insert uses a savepoint, so a refused
  write comes back as a changeset.
- A type stored with a longer trial or interval count than the new bounds can still be
  edited in its other fields: the bounds are checked on a change only.

## Validation

Run on this head merged with `main` (`561d3b5`), so for #81 and #82 as well:

- `mix test` on a database of its own: 2165 tests, 0 failures, none excluded.
- `mix compile --warnings-as-errors`, `mix format --check-formatted` and
  `mix credo --strict`: clean.
- `mix dialyzer`: passed; the 3 reported entries are the ones in the ignore file.
- Not checked in a browser or in a host application.
- After the merge, with the fix (`26dff8c`): 2168 tests, 0 failures; `mix precommit` clean.
