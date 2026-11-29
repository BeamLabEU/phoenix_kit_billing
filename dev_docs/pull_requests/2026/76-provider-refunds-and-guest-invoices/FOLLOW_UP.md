# PR #76 follow-up

- Checkout loads the stored invoice for the provider, compares currency and balance again under lock, and only returns a URL after recording its session. An abandoned session is sent to the provider for closure. The guest invoice suite covers a payment against a stale invoice and refusal to persist the old session.
- EveryPay's shared payment reference stays on the charge. Only an identifier distinct from the payment can deduplicate a refund. The EveryPay suite makes two partial provider refunds, then delivers the cumulative webhook and checks both rows and the remaining balance.
- A terminal failure or cancellation returned by the refund API leaves the ledger alone. The provider refund suite covers both Stripe responses.
- Fallback failure matching considers only unidentified rows and saves the confirmed ID on reversal. Subsequent deliveries can find that row and retry reconciliation. Tests cover a conflicting known ID and duplicate failure deliveries.
- In-flight reconciliation subtracts only newly recorded, unidentified refunds that could correspond to the request. A regression records a different identified refund during the provider request and checks both deductions. Manual refunds check for an existing ID while holding the invoice lock. The dialog suite verifies the duplicate-ID message and ledger count.

- Stripe session closure now checks an unexpected success response against the stored provider state. The void suite covers a provider that still reports the session open. Provider-side closure of a superseded session remains best effort, as documented in the README.

## Verification

`mix precommit` passed. The serial database-backed suite passed 1,812 tests. After the final Stripe closure change, the five affected refund, checkout and guest-invoice suites passed all 83 tests. Provider requests used test doubles.

## Claude review (0.29.1..92eb3af)

See [CLAUDE_REVIEW.md](CLAUDE_REVIEW.md). All fixed on `main` in one commit:

- **A Stripe refund retried after a lost answer was booked twice.** Stripe's
  `Idempotent-Replayed` header is now carried in the refund metadata, and a replayed refund is
  booked up to the charge's running total. Tests: `provider_refunds_test.exs` ("a retry after
  a lost answer, with the webhook booked between, is not doubled"; "a replayed refund nothing
  booked yet is booked once").
- **PayPal refunds had no idempotency.** The key is sent, hashed, as `PayPal-Request-Id`.
- **The public payment page leaked provider error bodies.** Only atom refusals are shown;
  anything else is logged and shown as a generic message. A revoked link clears the page, and a
  malformed `pay` event is ignored. Tests: `guest_invoices_test.exs` (three new).
- **The `js_sources/0` compat delegate was missing.** Added, and guarded in
  `compat_delegate_test.exs`.
- **`update_invoice/2` skipped the currency-precision check.** Added. Test:
  `provider_refunds_test.exs` ("is refused for a draft moved to it").
- **Atom-keyed billing metadata passed the guard.** Both key forms are now dropped. Test: the
  guest link-generation test.
- **Smaller fixes:**
  - An empty full-refund plan now returns `:already_refunded`.
  - `Errors.message(:already_recorded)` was added.
  - The duplicate activity row is skipped.
  - A short link secret now logs a warning.
  - The topic doc was corrected, and the clipboard rejection is caught.
- **A test was failing on `main`.** The stub in `order_payment_test.exs` now answers a
  session expire as Stripe does.
- **Docs:** the CHANGELOG "Unreleased" now covers the whole range. The README and AGENTS.md
  cover the replay rule, PayPal's and EveryPay's keys, the secret length and token log
  filtering.
