# PR #95: Close an open checkout when the money is taken another way

**Author:** timujinne (outside contributor)
**Reviewed head:** `88c12cf`, still open; it contains `main` at `668ec59`
**Verdict:** good to merge, with the fixes below on top. None of the findings lets money be
taken twice. The fixes are one follow-up commit, written on the reviewed head and tested there;
it goes to `main` once the PR is merged.

## What was checked

- **The charge path.** Claim, close, charge: the claim is committed first, the provider is
  asked outside any lock, and `settle_locked/6` reads the subscription, the invoice and the
  recorded sessions again under both locks. A session recorded in between sends it round again.
- **Every result has a handler.** `{:ok, :checkout_open}` at signup, renewal and dunning,
  `:payment_service_unanswered` on the guest page and in `start_order_payment/2`, the new
  void refusals in the dialog and in `void_open_invoices`.
- **The webhook side.** A session's own payment, a held one, a delayed one that fails and an
  expiry each find the record, whether it is the current session or an earlier one.
- **Upgrades.** Sessions recorded before this release have no `closed_at`; Stripe answers
  "expired" for them and the charge goes on. Providers that cannot close a session are not
  waited for.
- **Other packages.** No sibling checkout calls the functions whose results changed.

## Findings

### BUG - MEDIUM: a refund that voids the invoice can be answered as "nothing was written" (fix ready)

`after_refund_void/1` runs after the refund is committed, but, unlike `after_payment/2` and
`after_hold/2`, nothing caught a failure in it. The PR also gave its writes the admin's
short lock wait. When the invoice row is busy at that moment, the lock timeout leaves
`record_refund/3` as an exception, `LockWait.short/1` turns it into
`{:error, :subscription_busy}`, and the admin is told that nothing was written: the refund
is on the ledger, with no activity row. The same exception would reach the caller of
`refund_at_provider/3` after the provider paid the money back.

Fix: it goes through `outside_transaction/2` like the other two. Inside a caller's
transaction it now asks the provider nothing, which is the rule the PR states. The test
makes the closing fail with a record of a broken shape; the lock timeout itself was read,
not run.

### BUG - MEDIUM: two links made at once can close each other (fix ready)

`after_new_session/3` treated every session but its own as replaced, a newer one too. When
a second link is recorded between the first one's commit and its read, the first call closes
the second link and the second call closes the first: both customers' pages are dead until
somebody clicks again. `start_order_payment/2` is not affected (it holds the order lock); the
public payment page and the admin's pay button are.

Fix: a call whose session is no longer the current one leaves the closing to the newer
one's call.

### IMPROVEMENT - MEDIUM: a link handed out again took over the new request's return URLs (fix ready)

While the provider cannot say about a session, its link is given out again.
`start_order_payment/2` then wrote the new call's `success_url`, `cancel_url` and
`customer_email` on the old session's record. Once the provider answered again, a call with
those URLs was matched to a page that returns somewhere else.

Fix: only a session just opened gets the context of the call.

Left as it is: during such an outage the caller still gets a page opened with other return
URLs or another prefilled e-mail. The alternative is no link at all.

### NITPICK: the doc of `:checkout_not_found` said a void goes ahead (fix ready)

It is refused. The author had listed this one.

## Known to the author, not fixed here

- The provider's own "expired" event does not clear a `:checkout_unanswered` flag; an admin has to.
- A void that closes one session and is then refused over another leaves the first recorded as open.

Both are safe with money and need a decision about the flow more than a patch.

## Verification

- Reviewed head as it is: 2,691 tests, 0 failures, none excluded.
- With the fixes: 2,694 tests, 0 failures, none excluded; each of the three new tests was seen
  failing first. `mix precommit` passes.
- No live provider was called, and the pages were not opened in a browser.
