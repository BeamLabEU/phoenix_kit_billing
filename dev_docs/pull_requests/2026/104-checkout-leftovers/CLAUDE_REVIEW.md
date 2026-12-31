# PR #104: Follow up the reviews of checkout closing and refunded periods

**Author:** timujinne (outside contributor)
**Reviewed head:** `815ae6c`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

The PR is one of a stack (#96, #101, #103, #104, #98), merged in that order; this review is about
its own commits.

## What was checked

- **A card is asked only under the run's own mark.** A run that claimed an invoice without one
  returns `:skipped`, and the next run marks it first.
- **`checkout.session.expired`** lifts only a `:checkout_unanswered` flag, and only when no session
  on record is open or unaccounted for. The record is read under the invoice's row lock.
- **A refused void** records the sessions the provider confirmed closed, so a dead page is not
  handed out again.

Both points that the review of #95 left open are closed by this PR.

## Findings

None.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
