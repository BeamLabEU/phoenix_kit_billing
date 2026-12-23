# PR #71 review (Claude)

**PR:** trashing and restoring move an order's revision · **Author:** timujinne · **State:** merged (`26487b9`), released in 0.29.0 · **Reviewed:** 2026-12-23

No findings.

- `trashed_at` is a revision field, so both changesets bump the revision once, on the row already held `FOR UPDATE`; `updated_at` is kept.
- Both functions decide on the full stored row and broadcast that row, so they do not have the stale-buyer problem recorded in the #70 review.
