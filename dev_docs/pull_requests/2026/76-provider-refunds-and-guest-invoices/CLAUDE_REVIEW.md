# Review: everything since 0.29.1

- **Reviewed:** 2026-11-29
- **Reviewer:** Claude (Opus 5.5)
- **Scope:** `0.29.1..92eb3af`: PR #76 (provider refunds, failed-refund reversal, checkout
  closure, guest invoices and payment links, per-invoice topic, renewal cron), PR #74 (status
  badges), the CSP work for issue #75 (`ecea6c7`), and two dependency refreshes. It is filed
  under #76 because most findings are there. The Codex review of #76 and its fixes came first;
  its findings are not repeated.
- **Status:** fixed on `main`, see [FOLLOW_UP.md](FOLLOW_UP.md)

## Summary

The money paths hold up well. Lock discipline is consistent: provider calls happen outside
the invoice row lock, and the bounds are re-checked on the locked row. Reversal, void-undo and
reconciliation are idempotent across redeliveries. Two idempotency holes remained in the refund
path, one per provider. The public payment page showed provider error bodies to anonymous
visitors. Everything else is small.

## Issues found

### BUG - HIGH: a Stripe refund retried after a lost answer could be booked twice

`provider_refunds.ex` `unbooked_part/5`. The overlap with the webhook was measured from the
start of the current attempt.

- **Scenario:**
  - The admin refunds 10, and Stripe makes `re_1`, but its answer times out.
  - `charge.refunded` books -10 without a refund id.
  - The admin retries in the same dialog under the same key, and Stripe replays `re_1`.
  - The webhook row already existed when the retry read its baseline, so the retry booked
    another -10.
- **Outcome:** the ledger showed 20 refunded against Stripe's 10. A full-amount version would
  void the invoice and refund the order. No later event corrects it, because a replay emits
  no webhook.
- **Fix:** the Stripe provider reports `Idempotent-Replayed` in the refund's metadata. A
  replayed refund is booked up to the charge's running total (`refunded_total/1`, read before
  the lock), the rule the webhook uses. A fresh refund keeps the baseline rule, so a provider
  total that has not caught up yet cannot hide money that left.

### BUG - MEDIUM: PayPal refunds had no idempotency

`providers/paypal.ex`: every request carried a random `PayPal-Request-Id`, and
`:idempotency_key` was ignored. A retry after a lost answer refunded the payer twice.

- **Fix:** the key is sent, hashed, as the refund's `PayPal-Request-Id`.
- EveryPay's API takes no key. The moduledoc now says so instead of claiming every provider
  has one.

### BUG - MEDIUM: the public payment page showed provider error bodies

`web/guest_invoice.ex`: `Errors.message/1` on a Stripe error map renders `inspect/1` of it:
the API message (masked key), `request_log_url` and `doc_url`, shown to anyone holding the
link.

- **Fix:** only billing's own atom refusals are shown. Anything else is logged with the
  invoice number and shown as a generic, translated message.

### BUG - MEDIUM: `compat/billing.ex` did not delegate `js_sources/0`

Core resolves it with `function_exported?/3`, so a host registered under the legacy namespace
got no billing JavaScript, and the print and copy buttons did nothing.

- **Fix:** added the delegate, and listed `js_sources` in `compat_delegate_test.exs`'s
  surface.

### BUG - LOW: a link revoked while the page is open kept the invoice on screen

`web/guest_invoice.ex`: the `with` merged "the token no longer resolves" with "unknown
provider". The visitor saw "This payment method is not available." next to the stale invoice.
No payment was possible.

- **Fix:** an unresolved token clears the invoice and shows the invalid-link state. A `pay`
  event without a provider is ignored instead of crashing the LiveView.

### BUG - LOW: `update_invoice/2` skipped `:currency_too_precise`

A draft could be moved to a three-decimal currency after creation.

- **Fix:** a currency change is checked on the locked row, and refused with the same changeset
  error as `create_invoice/2`.

### BUG - LOW: an empty full-refund plan reported success

When `paid_amount` is 0 but a provider payment still looks refundable (refunded by hand),
`refund_at_provider(invoice, %{})` returned `{:ok, []}`, and the dialog flashed success.

- **Fix:** it now returns `{:error, :already_refunded}`.

### BUG - LOW (test): `main` had a failing test

`order_payment_test.exs` "starts again on a new invoice once the old one is void" failed at
`92eb3af`. The suite's Stripe stub answered the session-expire call with a session-creation
body. Since the stricter Stripe closure (`expire_checkout_session/1` checks an unexpected
answer against the stored state), that answer reads as `{:checkout_not_closed,
:unexpected_response}`.

- **Fix:** the stub answers an expire as Stripe does (`"status" => "expired"`).
- The code under test was right. The stub predated the closure change.

### IMPROVEMENT - MEDIUM: CHANGELOG "Unreleased" covered only the CSP work

The entry now covers refunds, failed-refund reversal, checkout closure, guest invoices,
events, the cron, PR #74, and the upgrade notes (void refusals, three-decimal currencies,
catch-all handler clauses, a hand-copied cron entry, token log filtering).

### IMPROVEMENT - MEDIUM: atom-keyed billing metadata passed the guard

`Invoice.keep_void_trail/1` dropped the billing-owned keys only as strings. With
`%{voided_by_refund: ...}`, a new invoice could carry a forged refund-void trail.

- **Fix:** both forms are now dropped.

### IMPROVEMENT - LOW

- `Errors.message(:already_recorded)` was missing, so a host got "Unexpected error". It now
  reuses the dialog's msgid, and the `record_refund/3` doc lists the return.
- A refund already in the ledger (`transaction: nil`) wrote a second
  `billing.refund_recorded` activity row with no resource. It is now skipped.
- A configured `:invoice_link_secret` under 32 bytes was ignored without a word. A warning is
  now logged, and the README says so.
- The payment token is a bearer credential in the URL. The README now shows adding `"token"`
  to `:filter_parameters`.

### NITPICK

- `Events.subscribe_invoice/1` documented the topic as `phoenix_kit:billing:invoice:<uuid>`.
  Fixed to `...:invoices:invoice:<uuid>`.
- The copy button's `clipboard.writeText` rejection was unhandled. It is now caught, and the
  guard covers a non-promise return.

### Not changed (noted)

- **A webhook row and a concurrent refund (narrow window).** When the webhook's API version
  includes `charge.refunds`, its row is identified, and a concurrent `refund_at_provider`
  treats it as separate money. The window is a dashboard refund landing during a slow refund
  commit. Booking every refund against the running total would close it, but it would book
  nothing for a fresh refund whenever a provider's total lags. The replay-only rule above
  keeps that risk out.
- **`void_invoice/3` inside a caller's transaction** calls the provider inside that
  transaction. The doc says "never under the lock", which assumes no enclosing transaction.
- **`InvoiceLinks.revoke/1` uses `repo.rollback`** for a missing invoice, unlike the project's
  `unwrap_transaction` style. This is harmless outside a caller's transaction.
- **Small UI items.** The guest page's due date is not localized. The refund dialog's "Max:"
  shows `paid_amount` rather than the provider-refundable amount. Some record-only refund
  flashes predate 0.29.1 and are still raw English.

## What was done well

- **Provider calls stay outside the lock.** The checks are repeated on the locked row:
  `check_transaction_fits`, the checkout re-check in `record_checkout_session/3`, and the void
  rounds.
- **Failure reversal is idempotent.** It is keyed on `reversed_by_uuid`, with the read-back
  failing the event for a redelivery rather than guessing.
- **Token design.** The token carries a generation, refuses drafts and trashed invoices, and
  the edit guard keeps the generation from being reset.
- **Strong tests.** Each fix in #76 came with a regression test, and the gettext files were
  complete across all six locales.

## Verdict

Ready to release once the follow-up fixes pass the gate. This should be a minor bump, since
`void_invoice/3` gained refusals and three-decimal currencies are refused.
