# Release review 0.32.0 (Claude)

**Scope:** everything since 0.31.0 (`0.31.0..1a32f43`: PRs #78, #79, #80 and the direct
commits) · **Reviewed:** 2026-12-28

**Verdict:** ready for the second review. The fixes below are in the release's working tree,
each with a test that fails without it unless noted.

## Fixed

### BUG - HIGH: dunning charges the card while the customer's payment is held

`create_checkout_session/3` and the pay pages stop while a payment is under review, but
`SubscriptionCharge` looked only at `payment_uncertain`. A customer who paid a past-due
invoice in another currency, or paid more than was left, was charged by the next dunning run
as well. Once the grace period or the attempts ran out, dunning also ended the subscription.
Now nothing is charged or ended while such a payment is held, and dunning looks again the
next day.

### BUG - HIGH: every refused Razorpay card stopped dunning

Left open by the review of #80. Razorpay answers a refused card with a 400
`BAD_REQUEST_ERROR`, which was treated as a charge that may have gone through: flagged, and
never retried until an admin ticked the box. The provider now returns
`{:not_charged, reason}` for it, and for any failure to create the order (nothing is charged
at that step). `GATEWAY_ERROR`, 5xx, timeouts and a payment timed out or pending at the bank
stay uncertain. The meaning of the codes is from Razorpay's error-handling documentation;
its text does not cover recurring payments separately.

### BUG - MEDIUM: a failed delayed payment left its Stripe session open on the invoice

After `checkout.session.async_payment_failed` the completed session was still recorded as
open, so the customer was sent back to it and a void was refused with `:checkout_completed`
until the session's expiry. It is now marked closed.

### IMPROVEMENT - MEDIUM: PayPal failures before the charge counted as uncertain

A refused OAuth login, an unknown currency and an over-precise amount all come before any
charge. They no longer stop dunning.

### NITPICK

- `:already_assigned` was missing from `Errors.error/0`.
- A Razorpay error body that is not JSON crashed the error handler (no test).

## Not fixed

- **IMPROVEMENT - MEDIUM: EveryPay's 4xx answers stay uncertain.** No public documentation was
  found saying which of them prove that no money moved, and a wrong guess charges twice.
  README says so.
- **IMPROVEMENT - MEDIUM: PayPal and Razorpay charges are booked without reading the returned
  status**, and PayPal's result carries the order's id, not the capture's. Both predate 0.31.0.
- **IMPROVEMENT - MEDIUM: a hand-recorded payment and its late webhook.** An admin who records
  an uncertain charge by hand gives no provider id, so the provider's webhook, if it comes
  later, is held as a second payment "to refund". It should be compared with the hand-made row
  before anything is refunded.
- **IMPROVEMENT - MEDIUM: money received on a part-paid invoice** is in no dashboard figure
  (review of #79): a product decision.

## Checks

2028 tests, 0 failures, none excluded, on core 3.14.1, which is both the locked version and the
floor. `mix precommit` clean.
