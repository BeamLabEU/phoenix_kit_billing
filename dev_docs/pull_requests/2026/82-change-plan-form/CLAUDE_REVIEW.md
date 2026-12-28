# PR #82 review (Claude)

**PR:** Fix a subscription's plan being impossible to change from its page · **Author:** timujinne · **State:** open when reviewed, merged 2026-12-28 (`f4c3252`) · **Head:** `1132f0fe` · **Reviewed:** 2026-12-28

The plan select on a subscription's page is inside a form, so its change event is sent.
`change_subscription_type/3` decides on the locked row, refuses a cancelled subscription,
a withdrawn plan and terms other than those shown, and writes the payment method with
the plan.

**Verdict:** ready to merge. No findings.

## Checked, fine

- Same defect elsewhere: the other fields with their own `phx-change` (order form,
  billing profile form, settings, subscription type form) are inside a form.
- The type and the payment method are read after the lock, so a change made during the
  wait is seen. The payment method is checked against the stored row's user.
- The options are optional and the default return keeps its shape, so the compat delegate
  and existing callers still work. The new refusals are listed in the PR.
- The broadcast carries the old type of the stored row and goes out after the
  transaction. A caller that wraps the call in its own transaction gets it before its
  commit, as before.
- After a refusal the modal stays open; core's flash is drawn above it (`z-[1000]`).
- In the Edit form a field nobody touched takes the stored value after a refusal, so the
  next Save does not write an old one back.
- The audit row holds uuids, prices and currency codes only.
- The new strings are translated in `et`, `ru`, `uk`, `de` and `fr`.

## Validation

Tested as part of #83, which contains this PR: see that review. Not checked in a browser.
