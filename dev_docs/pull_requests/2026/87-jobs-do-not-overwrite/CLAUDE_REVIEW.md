# PR #87 review: Do not let billing jobs write over a changed subscription, and refuse Extend on a billed period

- Author: timujinne
- Head reviewed: `209c642`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct. A subscription cancelled during a charge is no longer brought back as past due,
and one that moved on is not ended by an old job.

## Findings

### BUG - HIGH (older than this PR, fixed here): no renewal is queued on an older Oban schema

The four unique workers (`SubscriptionRenewalWorker`, `SubscriptionDunningWorker`,
`OrderEventWorker`, `InvoiceEventWorker`) used Oban's default states, and
`schedule_next_retry/1` used `Oban.Job.unique_states(:successful)`. Both include
`suspended` with the locked Oban 2.24.3. A database whose Oban schema is older than
version 14 does not have that state, so the insert fails: no renewal, no dunning retry,
no order or invoice event. Core found this in its own workers (core PR #1153).

Fixed in `2dd97be`: the states are written out, and `oban_unique_states_test.exs` fails on a worker
that does not do so. It is found by reading, and by core's finding; it was not reproduced
in billing against an old schema.

### For the release notes: subscriptions already stuck

A past due subscription that was extended before this change stays stuck. The PR
description has a read-only query that lists them.

## Verification

Reviewed and tested together with the other open PRs of this series (#84 to #90,
merged locally: #90 contains #84 and #86 to #89, #85 stands alone). On that tree with
the Oban fix described in the review of #87: the full suite and `mix precommit` pass
(counts in the review of #90). This PR was not tested on its own, and nothing was opened
in a browser or sent to a real payment provider.
