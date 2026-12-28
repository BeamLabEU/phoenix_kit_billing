# Release review 0.32.0 (Mistral Vibe, second review)

**Scope:** everything since 0.31.0, read against the first reviewer's
`CLAUDE_REVIEW.md`, with the deep pass on his uncommitted fixes (held payments,
uncertain charges, the Razorpay not-charged classification, the Stripe
`async_payment_failed` session closing) and on the signup/dunning lifecycle around
them · **Reviewed:** 2026-12-28

**Verdict:** two gaps found in the first reviewer's fixes, both reproduced with a
failing test before fixing and both fixed in the second-review commit (named at the
bottom). The rest of his fixes verified as correct. Ready for the release commit once
the gate is green.

## Fixed in this review

### BUG - MEDIUM: a Razorpay card refusal at signup did not end the subscription

`{:not_charged, reason}` was classified only in `SubscriptionCharge.uncertain?/2`,
never in `refusal?/1` — and the same tag covered two different situations: the
payment call being refused (400 `BAD_REQUEST_ERROR`) and the order creation failing
(charge never attempted). `first_charge/1` ends the subscription only when
`refusal?/1` says so, so a refused Razorpay card at signup landed in
`retry_first_charge/2`: the subscription was left past due with daily dunning against
a card that had said no, and the host got `{:first_charge_retrying, ...}` — where
every other provider's refusal ends the subscription, voids the invoice and returns
the reason. Reproduced before fixing: the new test got
`{:error, {:first_charge_retrying, {:not_charged, "Your payment was declined by the bank"}}}`
with the subscription past due.

Fix: the two situations get distinct tags. The payment-call refusal keeps
`{:not_charged, message}` and `refusal?/1` now treats it as a refusal (signup ends the
subscription, dunning counts the attempt as before); the order-creation failure
returns `{:charge_not_attempted, reason}`, which is neither a refusal nor uncertain —
dunning as usual, and a first charge goes past due for dunning instead of ending on a
transient failure. `Errors.message/1` and `Notifications.payment_failed_text/2`
render both tags. Tests: signup refusal ends + voids + queues no dunning; signup
order-creation failure leaves past due + dunning + no flag; `refusal?/1` and
`uncertain?/2` unit assertions.

### BUG - MEDIUM: a dunning run could end a subscription whose charge may have gone through

`process_dunning/1` checked the attempts cap and the grace expiry before `run/2` ever
saw `metadata["payment_uncertain"]`, and `period_payment_held?/1` deliberately
excludes the uncertain case. "Stops dunning for it" therefore held only because no
job is scheduled after the flag is set — a job fired by hand (the worker moduledoc
documents a manual trigger) with the grace period expired cancelled the subscription
and voided the invoice while the money may have been taken, exactly what the flag
exists to prevent. Reproduced before fixing: the new test's `dun/1` returned
`{:ok, %Subscription{status: "cancelled"}}`.

Fix: a pre-check in `process_dunning/1` — `SubscriptionCharge.period_payment_uncertain?/1`
(new, beside `period_payment_held?/1`) logs and returns `{:ok, :payment_uncertain}`
with no retry queued; `confirm_no_payment_taken/1` queues the retry when the admin
clears the flag. Ordered after `period_paid?/1` (booked money wins) and before the
held-payment check (the stronger stop wins when both marks are on) and before both
cancel paths.

## Verified (the first reviewer's fixes)

- **Held payment stops dunning entirely.** Charge and cancel both skipped, next look
  tomorrow, and the retry after `resolve_unbooked_payment/3` charges normally.
- **Razorpay renewal classification.** Refused card → dunning, no flag; 5xx,
  `GATEWAY_ERROR` and timeout/pending reasons → uncertain flag, no dunning;
  order-creation failure → dunning, no flag; a non-JSON error body no longer crashes
  the handler.
- **Stripe `async_payment_failed` closes the recorded session.** Only that event
  carries `session_id`; every other `payment.failed` no-ops through the nil guard,
  and `mark_checkout_session_closed/3` matches on the recorded session id, so a
  foreign id closes nothing. The void-after-failure test passes.
- **PayPal pre-charge failures** (`:authentication_failed`, and `:unknown_currency` /
  `:fractional_amount` from `MinorUnits`, before any request) no longer count as
  uncertain.
- **Core floor.** `mix.exs` requires `phoenix_kit >= 3.14.1 and < 4.0.0`; no `Jason.`
  reference remains in `lib/`.

## Not fixed, deliberately

- **EveryPay's 4xx answers stay uncertain.** No public documentation says which prove
  no money moved; the first reviewer's call, agreed.
- **`charge_error/1`'s reason regex** (`timed_out|timeout|pending`): a 400
  `BAD_REQUEST_ERROR` with no `reason` field reads as a refusal. It is the documented
  heuristic from Razorpay's error docs; a wrong guess either double-charges or ends a
  signup, so it stays as the first reviewer set it — recorded here for `FOLLOW_UP.md`.
- **The renewal worker leaves a subscription `active`** (not past due) when its new
  period's invoice holds a payment: `run/2` returns `{:ok, :payment_under_review}` and
  the daily batch re-looks harmlessly — no charge while held, and the held payment
  itself alerted the admins. Acceptable; noted, not changed.
- **NITPICK:** `create_subscription/2`'s `@doc` does not list
  `{:error, :payment_under_review}` — unreachable on a brand-new invoice
  (`first_charge/1` keeps the clause for the shape's sake), so documentation only.

## Checks

- New tests: 4 (2 signup Razorpay, 1 dunning-while-uncertain, 1 `refusal?/1` unit),
  plus new assertions in the existing `uncertain?/2` test — each failed before its
  fix for the reason above (the suite count moves 2028 → 2032).
- `mix test` on the touched and neighboring files during the review: 33 + 294 tests,
  0 failures.
- Full gate after the fixes: `mix precommit` clean (compile --warnings-as-errors,
  deps.unlock --check-unused, hex.audit, format --check-formatted, credo --strict,
  dialyzer) and the full suite **2032 tests, 0 failures** (355.6s), on core 3.14.1.

## Commits

- `7633ab8` — the fixes above with their tests and the doc updates (carries the
  first reviewer's uncommitted fixes as well); pushed to `main`.
- This review file and `CLAUDE_REVIEW.md` are filed in the commit beside this one.
- Left uncommitted for the release commit, per the maintainer: the `0.32.0` version
  bump in `mix.exs` and the `0.32.0` CHANGELOG entry (which already describes the
  second review's fixes).
