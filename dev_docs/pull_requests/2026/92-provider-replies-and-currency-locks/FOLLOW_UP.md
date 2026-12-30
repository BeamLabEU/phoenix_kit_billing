# PR #92: follow-up

- **A provider's reply still reaches the admin notification** (`CLAUDE_REVIEW.md`,
  IMPROVEMENT - MEDIUM): fixed on `main` after the merge, at the maintainer's word.
  `Notifications.payment_failed/2` names the codes of a reply through `LogBrief.brief/1`,
  as the log does, and for a reason that is only a text it says to see the payment
  provider. Test in `payment_review_test.exs`.
- **The refresh task prints a raised provider's message** (NITPICK): left as is.
