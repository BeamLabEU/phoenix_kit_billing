# PR #99: Tell a customer who pays by invoice about the renewal invoice

**Author:** timujinne (outside contributor)
**Reviewed head:** `115bbd3`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

## What was checked

- **Once per period.** Only the run that moves the subscription to past due reaches the send.
- **After the commit**, and wrapped, so a failed notification cannot undo the renewal.
- **The period moved on meanwhile.** The invoice of the period is then not found and nobody is
  notified, which is right: it was paid.
- **The link.** An invoice without an order links to its signed payment page; one with an order
  keeps the orders page.

## Findings

None.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
