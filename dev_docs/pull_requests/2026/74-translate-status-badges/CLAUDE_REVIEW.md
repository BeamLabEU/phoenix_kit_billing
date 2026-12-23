# PR #74 review (Claude)

**PR:** translated status badges and billing profile type · **Author:** timujinne · **State:** merged (`046ae56`) · **Reviewed:** 2026-12-23

Read on current `main`, after the follow-up `0e40f1d`.

## Findings

### NITPICK: the transaction type badge is still English (not fixed)

`TransactionTypeBadge.format_type/1` capitalizes the raw type. It was outside this
PR's scope and is left for a translation pass.

## Checked, fine

- Both badges have a label for every status in `Order.statuses/0` and `Invoice.statuses/0`; an unknown status shows as its raw value.
- The order labels have their own `msgctxt`, so they do not take the form of a button or filter with the same English word.
