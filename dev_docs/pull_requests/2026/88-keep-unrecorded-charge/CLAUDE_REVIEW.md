# PR #88 review: Keep a subscription charge that could not be recorded, and do not charge it again

- Author: timujinne
- Head reviewed: `04922da`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct. Everything that can fail after the provider took the money ends in a handled
result, so the job is not retried. I read through the case where the database commits and the
connection is lost on the answer: the charge is then found in the ledger, no entry is
kept and no alert is sent.

## Findings

### Note: "Dealt with" can charge the customer again

Marking a held charge as dealt with queues a new attempt on an unpaid invoice. The
confirmation says so, and says to cancel the subscription first if that is not wanted.
Worth telling the people who use the page.

## Verification

Reviewed and tested together with the other open PRs of this series (#84 to #90,
merged locally: #90 contains #84 and #86 to #89, #85 stands alone). On that tree with
the Oban fix described in the review of #87: the full suite and `mix precommit` pass
(counts in the review of #90). This PR was not tested on its own, and nothing was opened
in a browser or sent to a real payment provider.
