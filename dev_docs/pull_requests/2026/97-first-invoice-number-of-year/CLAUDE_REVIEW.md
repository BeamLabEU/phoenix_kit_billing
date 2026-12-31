# PR #97: Fix the first invoice number of a year counting invoices of other prefixes

**Author:** timujinne (outside contributor)
**Reviewed head:** `7a18c85`, on `main` at `0ef5127`
**Verdict:** correct, no changes needed.

## What was checked

- **The bug is real and published.** 0.32.0 has the same seed: the count of the year's
  invoices or the highest number with any prefix. Five of the twelve new tests fail on
  `main`'s code, on the three points the description names.
- **The switch to the new rule.** `own_numbers_only?/2` needs a counter row of an earlier
  year, of any scope. Such a row can only come from a create that used the counters, so an
  install still carrying numbers from before them keeps the old seed.
- **A missed number is not issued twice.** What the new seed does not see (rows written
  before 31 December) meets the unique index on `invoice_number`, and the create goes on
  with the next free number.
- **The run query.** The filter applies before `row_number()`, so rows of other prefixes
  (no number) and lower ones do not shift the distance; `distinct` keeps two paddings of one
  number from doing so. The pattern matches the number just found taken, because the
  counter pads to four digits.
- **Receipts, orders and transactions** take the same path as before. Receipts have no
  unique index, so leaving them on the wide seed is right.
- **Locks.** The new queries only read; the lock order does not change.

## Findings

None.

## Known limits (not faults of this PR)

- The first January after an install starts using counters still follows the new rule only
  if at least one number was generated before the year began. An install that updates now
  and creates nothing until January starts that year with the old seed.
- A number mistyped on a row of the year itself still moves the counter there, as before.
- The fix takes effect only where it is installed before the first generated invoice of the
  year. A later update does not close a gap already made.

## Runs

- Full suite in four parts: 2706 tests, 0 failures.
- `mix precommit`: passed.
- Not run: several application versions side by side, a schema prefix other than the default.
