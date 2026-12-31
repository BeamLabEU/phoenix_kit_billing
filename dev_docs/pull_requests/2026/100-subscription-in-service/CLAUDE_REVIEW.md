# PR #100: Add a way to ask whether a user has a subscription's service now

**Author:** timujinne (outside contributor)
**Reviewed head:** `7528f52`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

## What was checked

- **The date rules** of `Subscription.in_service?/2` against what the renewal and dunning workers do:
  a period that is over but not handled yet counts, a grace period that is over does not.
- **Input.** `nil` and a string that is not a uuid give no features instead of raising.
- **Queries.** One per call.
- **`active?/1` is unchanged**, so no existing caller changes its answer.

## Findings

None.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
