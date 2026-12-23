# PR #72 review (Claude)

**PR:** `trash_order/2` takes an optional reason · **Author:** timujinne · **State:** merged (`26487b9`), released in 0.29.0 · **Reviewed:** 2026-12-23

No findings.

- The note is appended to the stored `internal_notes`, in the same write as the trash fields.
- A blank reason leaves the notes alone; length is cut by the `normalize_reason/1` that cancelling and reinstating use.
