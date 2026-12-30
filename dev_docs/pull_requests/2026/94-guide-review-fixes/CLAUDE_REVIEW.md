# PR #94: Fix guide review findings: provider names, PayPal card, EveryPay currency menu

**Author:** mdon
**Reviewed head:** `884afb0`, still open; read against `main` at `480f7a5`
**Verdict:** good to merge. One missed place, fixed on `main`.

## What was checked

- **EveryPay currency menu.** The menu lists every site currency, disabled ones too, plus
  a stored code that is not among them, so saving another field never changes it. Codes
  are stored upper-case by `Currency`, so the comparison holds. A code outside the list is
  refused before anything is written.
- **Provider names** go through `format_payment_method_name/1`, which takes a missing or
  unknown provider too.
- **PayPal card.** The note matches the code: PayPal has no hosted checkout here, and a
  saved method can be charged.
- **Translations.** The nine removed messages are no longer used in `lib/`. Every new one
  has a text in `de`, `et`, `fr`, `ru` and `uk`, and no hand-kept tab label was lost.

## Findings

### IMPROVEMENT - MEDIUM: the subscription page still showed a raw provider key (fixed)

The Payment Method card on the same page said "Provider: everypay". It now uses the same
helper. Fixed on `main` in the commit that adds this file, with a test in
`payment_review_pages_test.exs`. The lines do not touch this PR's, so the two merge
cleanly.

### NITPICK: the README still says "blank means unknown"

In two places, for a field that is now a menu with "Unknown". The stored setting is still
blank in that case, so it is not wrong.

## Merging

Conflicts with #93 in all seven translation files; see that review for how to resolve it.

## Verification

Merged with #92 and #93 in a scratch copy: 2,570 tests, 0 failures, none excluded.
`mix precommit` on that copy: passes. The fix on `main`: 649 web tests, 0 failures, and
`mix precommit` passes. Not checked in a browser.
