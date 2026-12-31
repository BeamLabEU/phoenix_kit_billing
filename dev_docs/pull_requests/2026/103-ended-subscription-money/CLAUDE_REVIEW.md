# PR #103: Do not charge a refunded period again, and settle what an ended subscription leaves behind

**Author:** timujinne (outside contributor)
**Reviewed head:** `aa43609`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

The PR is one of a stack (#96, #101, #103, #104, #98), merged in that order; this review is about
its own commits.

## What was checked

- **A refunded period** is found through `metadata["voided_by_refund"]` and moves on without a
  charge, unless another invoice of the period stands or the subscription is set to cancel.
- **No plan to move by.** Such a period is dunned as usual, so the cap and the grace period end it.
- **An ended subscription.** Clearing the flag voids its invoice, a late payment is reported to
  admins, and the admin pages no longer offer a retry that is always refused.
- **Voiding during a charge** is refused with `:subscription_busy`, before and under the row lock.

## Findings

None.

## For the release notes

After a full refund that comes before the period has moved on, the subscription stays active and
moves on without a charge. An operator who wants it to end cancels it.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
