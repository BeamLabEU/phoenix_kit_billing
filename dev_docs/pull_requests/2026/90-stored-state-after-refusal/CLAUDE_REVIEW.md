# PR #90 review: Show the stored state after a refused admin action, and protect the default currency

- Author: timujinne
- Head reviewed: `265e157`
- Reviewer: Claude
- Date: 2026-12-29

## Verdict

Correct. The default currency rule is decided on the locked row, and a concurrent change
of default is seen because the new default is written before the lock is released.

## Findings

### NITPICK: new German and French texts are partly missing

Ten new messages of the series are empty in `de` and `fr` and show in English. Both
catalogs already had many empty entries. `en`, `et`, `ru` and `uk` are filled.

## Verification

On #84 to #90 merged locally: 2,415 tests, 0 failures, and `mix precommit` passes. The
same again with the Oban fix (see the review of #87) and its test: 2,416 tests,
0 failures, `mix precommit` passes. The PRs were not tested one by one, and nothing was
opened in a browser or sent to a real payment provider.
