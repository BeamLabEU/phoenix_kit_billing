# PR #84 review: Fix the default tax rate being read three ways, and a ticked trial charging at once

- Author: timujinne
- Head reviewed: `c335137`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct. `TaxRate` is now the only reader, and the settings page, the order form and the
charge agree. A ticked trial with unusable days refuses the save on the server, so the
card is no longer charged against the tick.

## Findings

### For the release notes: some sites will charge a different tax

`24,5` was charged as 24% and is now 24.5%. A value that cannot be read (`24abc`, `200`,
`-5`) now charges no tax. This is right, but it changes money: an admin should open
billing settings once after the update. The page shows the error at the field.

### NITPICK: an unreadable rate still lets subscriptions and checkout through untaxed

Left as is by the PR, with a log line. The new order form refuses instead. Refusing a
renewal over a setting would be worse, so not changed.

## Verification

Reviewed and tested together with the other open PRs of this series (#84 to #90,
merged locally: #90 contains #84 and #86 to #89, #85 stands alone). On that tree with
the Oban fix described in the review of #87: the full suite and `mix precommit` pass
(counts in the review of #90). This PR was not tested on its own, and nothing was opened
in a browser or sent to a real payment provider.
