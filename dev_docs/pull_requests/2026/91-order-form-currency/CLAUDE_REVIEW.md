# PR #91: Fix the order form changing the currency of an order on save

**Author:** timujinne (outside contributor)
**Reviewed head:** `7c5b666`, merged locally with `main` at `f93cfa8`
**Verdict:** good to merge. No bugs found, no fixes made.

## What was checked

- **The stored currency is always offered and selected**, listed once, after the enabled
  ones. It is read from the database and not from what was submitted.
- **An untouched currency is not sent.** `drop_untouched_currency/2` compares with the
  currency the form last showed from the database. After a refused save in which the
  operator had picked one, it is always sent, so picking the first one back works.
- **New amounts under a currency somebody else changed are refused** on the locked row
  (`:expected_currency`), before anything is written. The option is sent only with a new
  total and only when no currency was picked, so a note alone still saves. The second save
  expects the currency the form then shows.
- **`update_order/2` behaves as before** for other callers; the compat module delegates
  the new arity too.
- **Subscription types:** an empty currency is left out of the params, so a stored type
  keeps its own and a new one takes the base currency; with none it is refused instead of
  becoming EUR through the schema's default.
- No other currency select in the package has the same fixed or filtered list.

## Findings

### NITPICK: two messages have no German or French text

"Select a currency..." and "The currency of this order was changed. ..." are empty in
`de` and `fr`, like others in this package. They show in English there.

The limits the PR names itself (a reconnect with the select focused, a crafted currency
code, `base_currency` and `exchange_rate` left as they were) are as before the change.

## Verification

2,456 tests in four parts, 0 failures; `mix precommit` passes. Not checked in a browser
here; the PR describes a run in Chromium.
