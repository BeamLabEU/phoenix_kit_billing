# PR #85 review: Fix lists crashing on a hand-edited address or event, and a plan number the database cannot hold

- Author: timujinne
- Head reviewed: `f834e7b`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct, no changes needed. The five lists take only text, the page past the end falls
back to the last one (the reload ends, as the new page is always within the count just
read), and the price and sort order limits match their columns.

## Findings

None.

## Verification

Reviewed and tested together with the other open PRs of this series (#84 to #90,
merged locally: #90 contains #84 and #86 to #89, #85 stands alone). On that tree with
the Oban fix described in the review of #87: the full suite and `mix precommit` pass
(counts in the review of #90). This PR was not tested on its own, and nothing was opened
in a browser or sent to a real payment provider.
