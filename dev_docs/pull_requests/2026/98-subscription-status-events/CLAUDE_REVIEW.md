# PR #98: Announce subscription renewals and status changes

**Author:** timujinne (outside contributor)
**Reviewed head:** `083bbc8`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

The PR is one of a stack (#96, #101, #103, #104, #98), merged in that order; this review is about
its own commits.

## What was checked

- **After the commit.** `SubscriptionCharge` notes what its transaction wrote and announces it once
  that one is committed; nothing is sent from inside a transaction.
- **Nothing changed, nothing sent.** The comparison is of the row before and after the write.
- **With #99.** The charge's `{:pays_by_invoice, _}` answer passes through the announcing step
  unchanged, so a renewal by invoice both announces `past_due` and notifies the customer.
- **Subscribers.** A strict `handle_info/2` needs a catch-all clause for the two events, which were
  declared before but never sent. Worth a line in the release notes.

## Findings

None.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
