# PR #86 review: Refuse Extend and Cancel on a subscription that changed since the page was opened

- Author: timujinne
- Head reviewed: `9d9a09e`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct. Both actions are decided on the stored row under its lock, and
`cancel_subscription/2` without `if_unchanged` behaves as before, so hosts are not
affected. Release it together with #87, as the PR says.

## Findings

None.

## Verification

Reviewed and tested together with the other open PRs of this series (#84 to #90,
merged locally: #90 contains #84 and #86 to #89, #85 stands alone). On that tree with
the Oban fix described in the review of #87: the full suite and `mix precommit` pass
(counts in the review of #90). This PR was not tested on its own, and nothing was opened
in a browser or sent to a real payment provider.
