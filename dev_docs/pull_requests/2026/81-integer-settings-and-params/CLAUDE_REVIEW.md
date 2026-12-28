# PR #81 review (Claude)

**PR:** Fix crashes on a number that is not a number · **Author:** timujinne · **State:** open when reviewed, merged 2026-12-28 (`c52cb1b`) · **Head:** `206deba6` · **Reviewed:** 2026-12-28

The two dunning settings, the `?page=` / `?per_page=` of the admin lists and the trial
badge of the subscription type form no longer raise on a value that is not a number.

**Verdict:** ready to merge. Nothing below blocks it.

## Findings

### NITPICK: the dunning settings are now read through the settings cache (not fixed)

`Settings.get_integer_setting/2` reads the cache, `get_setting/2` did not. On another
node a changed attempts cap or grace period is seen up to five minutes late, so one more
or one fewer attempt can be made. The PR says so. Billing's other settings are read the
same way, and no period is charged twice, so it stays.

## Checked, fine

- `mark_past_due/1` runs after the provider was asked; every value now gives a number,
  kept between 0 and 36 500 days before `DateTime.add/3`.
- The attempts cap is only compared, so its size does not matter; `0` and a negative cap
  behave as before.
- `ListParams` keeps the largest OFFSET within a bigint and takes lists and maps
  (`page[]=2`). No other list in `lib/` parses these params itself.
- The other `String.to_integer/1` calls in `lib/` read digits matched by a regex, or what
  a provider sent, not what a person typed.
- Both new core calls are in `CoreCompat.runtime_calls/0`; core 3.14.1 has them.

## Validation

Tested as part of #83, which contains this PR: see that review.
