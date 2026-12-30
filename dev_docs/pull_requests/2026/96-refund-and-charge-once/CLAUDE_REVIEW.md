# PR #96: Keep a refund or a charge from taking money twice

**Author:** timujinne (outside contributor)
**Reviewed head:** `f6d0e8b`, a draft stacked on #95; read as the difference to #95 (`88c12cf`)
**Verdict:** the design holds. One bug to fix before it leaves draft. Nothing was changed
here, as the branch is still being worked on.

## What was checked

- **The mark comes before the request.** `refund_pending` is committed under the invoice lock
  that checked the rules, and a second payment of a split refund gets its own mark.
- **A repeat is the same request.** Payment, amount, description, reason and key come from the
  mark, so Stripe does not refuse the key for changed parameters.
- **What counts as a refusal.** For all four providers a timeout, a 5xx, a 409 and an
  unreadable success are unknown; only statuses that say no money moved are plain errors.
- **Settling.** A row from this call, the webhook or an admin takes the mark off in the
  transaction that books it, and is stamped with the request.
- **Razorpay.** A 400 is read back by receipt before it counts as a refusal; old order ids
  stay unclosable with the provider on or off.
- **Transactions.** `run/2`, `first_charge/1` and `refund_at_provider/3` write nothing inside
  a caller's transaction.
- **Other packages.** No sibling checkout calls `refund_at_provider/3`, so the new
  `{:refund_already_recorded, held}` answer surprises nobody there.

## Findings

### BUG - MEDIUM: EveryPay is not asked before "it did not go through" is accepted (not fixed)

`ProviderRefunds.made_at_provider?/2` reads the running total for Stripe only, and sends
every other provider to `refund_made?/2`. EveryPay does not implement that one, so the
answer is "not supported" and the admin's word is taken. But EveryPay does implement
`refunded_total/1`, and it is the one provider without idempotency keys, so a wrong word
there costs a second refund.

Run against the PR's own simulated provider: a 30.00 refund is made and its answer lost, ten
minutes later `confirm_no_refund_made/2` answers `{:ok, ...}` while
`Providers.refunded_total/2` says 30.00, and refunding 30.00 again returns 60.00 in all. With
the Stripe branch taken for `"everypay"` too, the same steps answer
`:refund_found_at_provider` and 30.00 is returned.

Suggested: ask `provider_refunded_total/2` first for any provider and `refund_made?/2` only
when it is `:unknown`, which is also what the callback's doc describes, and add `everypay` to the
providers of the test "is not believed when ... shows a refund the ledger lacks".

### Carried over from #95

The fixes in the review of #95 apply to this branch too once it is rebased.

## Verification

- Reviewed head: 2,799 tests, 0 failures, none excluded (the PR says the full suite had not
  been run on this head). `mix precommit` passes.
- No live provider was called, and the refund dialog was not opened in a browser.
