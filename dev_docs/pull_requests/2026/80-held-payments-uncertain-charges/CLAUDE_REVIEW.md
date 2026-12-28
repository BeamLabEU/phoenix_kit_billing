# PR #80 review (Claude)

**PR:** Hold payments that cannot be booked safely; fix webhook handling and subscription charging · **Author:** mdon · **State:** open when reviewed · **Head:** `b169c782` · **Reviewed:** 2026-12-27

Payments billing cannot book are kept on the invoice for an admin; a charge that may
have gone through on a provider without idempotency keys is not retried; delayed Stripe
payments, Razorpay event ids, resumes after a lapsed pause, overdue invoices and the
provider settings are fixed.

**Verdict:** the design is sound. Merged together with the follow-up commit `4c0adaf`: two of the
findings below can cost a customer or the shop money. Every finding marked "fixed"
is in that commit, with a test that fails on this PR's head (the last nitpick has none).

## Findings

### BUG - HIGH: every Razorpay renewal is reported as a second payment to refund (fixed in `4c0adaf`)

Razorpay's `charge_payment_method/3` returned no `provider_transaction_id`, so the ledger
row of a renewal carried no payment id that `charge_in_ledger?/2` looks at. Razorpay then
sends `order.paid`, whose notes name the invoice. The invoice is paid and the payment is
not found on it, so this PR holds it as `second_payment` and tells the admins to refund
it at the provider: a good payment. Before the PR the event was answered `:already_paid`.

The fix records the id (`razorpay_payment_id`, which is what the recurring endpoint
answers, or `id`), and the ledger check also reads the stored `ChargeResult`'s `id`, for
rows booked before.

### BUG - HIGH: the new subscription form invites a second charge (fixed in `4c0adaf`)

`create_subscription/2` returns `{:error, {:payment_uncertain, _}}` with the subscription
created and the card possibly charged. The form handled only `:first_charge_retrying`; this
one stayed on the form with "Failed to create subscription" and a live Create button.
Another click makes a second subscription and charges again, which is what the uncertain
state exists to prevent. `:charged_not_recorded` (now also a currency mismatch) had the
same problem. Both now go to the subscription that was created.

### BUG - MEDIUM: an old "I checked" clears a newer uncertain charge (fixed in `4c0adaf`)

`clear_payment_uncertain/1` removed whatever flag the row had. With two tabs open on one
attempt: the first confirms, the retry times out as well, the second tab's click then
clears the new flag and queues a third charge nobody checked. The flag now has an id, and
only the one the admin saw is cleared; otherwise `{:error, :payment_uncertain}`. Confirming
a flag that is already gone no longer queues another retry.

### BUG - MEDIUM: `start_order_payment/2` goes round the new checkout rules (fixed in `4c0adaf`)

- An order paying by PayPal had its invoice created and sent, and only then got
  `:not_supported`. The same for EveryPay on an account in another currency. Both are now
  refused before an invoice is opened (`:provider_not_available`, `:currency_not_supported`).
- An open session is reused without calling `create_checkout_session/3`, so a buyer whose
  payment is under review was sent back to pay again. Now `:payment_under_review`.

### IMPROVEMENT - HIGH: ordinary Razorpay refusals stop dunning (not fixed, for the author)

`uncertain?/2` treats everything but the listed refusals as "may have gone through".
Razorpay's `handle_response/1` turns every HTTP error into its description text, so a
refused card is never `:card_declined`: each one is flagged, alerts the admins and gets no
retry until someone ticks the box. EveryPay's 4xx answers (`%{"status" => 422, ...}`) are
treated the same. It errs on the safe side - nothing is charged twice - but it is not the
"refusals keep today's path" of the description. Not changed here: which 4xx answers prove
that no money moved is a question about each provider's API, and a wrong guess charges twice.

### NITPICK: "Clear credentials" kept EveryPay's account currency (fixed in `4c0adaf`)

The next account entered would have had its invoices refused in the old account's currency.

### NITPICK: comments separated from what they describe (fixed in `4c0adaf`)

In `stripe.ex` (the minor-unit note above the async events) and `subscription_charge.ex`
(the void-invoice note above `current_period_invoice/1`).

## Older than this PR, not fixed

PayPal and Razorpay charges are taken as successful without looking at the returned
status, so the "non-final state" rule works on EveryPay only. PayPal's `ChargeResult.id` is
the order's id, not the capture's, so once its webhooks can be verified its renewals will
hit the first finding too.

## Checked, fine

- Stripe renewals: the PaymentIntent id is found through `provider_data.metadata`.
- EveryPay: the synchronous charge and the callback use the same `payment_reference`.
- `mark_overdue_invoices/0` against a payment in flight: the `UPDATE` re-checks `sent`.
- A renewal queued before a pause cannot charge the re-anchored period: `due?` compares
  the period end under the lock.
- `payment_status` is sent by Stripe only, so the unpaid-session rule affects no other provider.

## Checks

Both PRs and the follow-up commit merged onto `main` with core 3.14.1 from Hex: 2021 tests,
0 failures, none excluded; compile with warnings as errors, format, credo and dialyzer clean.
