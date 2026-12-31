# PR #106: Use core's shared pieces: migration reader and components

**Author:** mdon
**Reviewed head:** `358b3e2`, merged into `main` on core 3.15.0
**Verdict:** good; two texts stayed in English, both fixed.

## What was checked

- **The migration reader.** The module's marker format is kept. A failed read now raises instead of
  counting as version 0, which would have made `mix phoenix_kit.update` run the chain from V1.
- **Templates.** Events, form names, ids and conditions of the replaced modals, tables, tabs, search
  boxes and selects were compared with the old ones.
- **The merge.** `invoice_detail.html.heex` conflicted with the refund dialog of #96. The PR's
  structure was kept, with #96's "already recorded" question inside the modal, above its buttons.
  In `migrations.ex` the PR's reader was kept with #97's documentation.
- **Catalogues.** After the merge no message of either side was lost or changed in any of the six
  languages.

## Findings

### BUG - MEDIUM: dates on the "Customer billing" project tab stay in English (fixed)

Dates now come from `PhoenixKit.Utils.Date`, which reads core's Gettext backend. The projects module
embeds this tab outside core's routes, and the tab set only billing's backend, so a Russian tab had
English months. It also passed a dialect such as `ru-RU` on as it was, for which billing has no
catalogue, so its other texts were in English too. Both backends are now set, each to a language it
has. Fixed in `84b5ee3`, with a test.

### IMPROVEMENT - MEDIUM: subscription statuses are shown in English in every language (fixed)

`<.status_badge>` was given no label, so core made one from the stored value: "Past due" on a
Russian page. Before the PR it was the raw `past_due`, so this is not a regression, but the badge is
where to fix it. `SubscriptionHelpers.status_label/1` now names the five statuses in `et`, `ru`,
`uk`, `de` and `fr`, under a Gettext context of their own because an order's "Cancelled" has another
gender in Russian. Fixed in `84b5ee3`, with a test.

### IMPROVEMENT - MEDIUM: the tests of the new reader never ran (fixed)

They were tagged `:needs_unreleased_core` and left out of every run until a core with `ModuleChain`
was published. 3.15.0 is that core and is now the floor, so the tag and the exclusion are gone. The
tests pass.

### NITPICK: `CoreCompat` is gone, and its boot-time report with it (left as it is)

The PR removes the list of core functions billing calls, and the check that logged a missing one at
boot. `mix compile --warnings-as-errors` finds the same gaps when this package is built, and no
other module has such a list. What is lost is the log line on a host that resolves a newer core
which dropped something.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
