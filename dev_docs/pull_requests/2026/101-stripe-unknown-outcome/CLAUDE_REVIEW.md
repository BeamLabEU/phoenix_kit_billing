# PR #101: Repeat a Stripe charge with no clear answer as it was, instead of retrying it as new

**Author:** timujinne (outside contributor)
**Reviewed head:** `3d2ca9b`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

The PR is one of a stack (#96, #101, #103, #104, #98), merged in that order; this review is about
its own commits.

## What was checked

- **The mark comes before the request** and holds the whole request, so a repeat sends the same
  parameters under the same key and Stripe answers with the first result.
- **The time limit.** Repeats stop 23 hours after the first send, inside the 24 hours Stripe keeps a
  key.
- **What settles a repeat.** Only an answer about the payment. A provider switched off or a rejected
  request leaves it waiting.
- **Dunning.** No attempt is counted while the outcome is open, and neither the attempts cap nor the
  grace period ends the subscription.
- **An admin's "no payment was taken"** moves on to a new key, so the old answer is not replayed.

## Findings

None.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
