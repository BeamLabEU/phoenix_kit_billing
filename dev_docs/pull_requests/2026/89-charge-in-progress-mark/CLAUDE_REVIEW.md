# PR #89 review: Do not charge a subscription again while a charge is in progress or was left unfinished

- Author: timujinne
- Head reviewed: `40d3c35`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct. The mark is committed before the provider is asked and is taken off in the
charge's own transaction, so it stays exactly when nothing was committed. An older node
during a rolling deploy reads the mark as a charge that may have gone through, and does
not charge.

## Findings

### Known limit: Stripe is not marked

Stripe relies on its idempotency key, which it may forget after 24 hours. A process that
dies during a Stripe charge can be followed by a second charge if the next run comes later
than that. The PR says so and leaves it for a separate change.

### Known limit: an admin may be asked about a charge that never happened

A process that dies, or a database error, between the mark and the call to the provider
leaves the same mark. After 10 minutes the subscription goes past due and an admin is
asked to check the provider. This is the safe side: nothing can tell the two apart.

### Known limit: a hanging provider holds a database connection for up to 180 s

The provider is asked inside the transaction, as before, now with a longer limit. The
billing queue runs up to 10 jobs, so a host with a small pool should lower that number.

## Verification

Reviewed and tested together with the other open PRs of this series (#84 to #90,
merged locally: #90 contains #84 and #86 to #89, #85 stands alone). On that tree with
the Oban fix described in the review of #87: the full suite and `mix precommit` pass
(counts in the review of #90). This PR was not tested on its own, and nothing was opened
in a browser or sent to a real payment provider.
