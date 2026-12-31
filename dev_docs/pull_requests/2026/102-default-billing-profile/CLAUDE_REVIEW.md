# PR #102: Keep a default billing profile when the current default is set again

**Author:** timujinne (outside contributor)
**Reviewed head:** `09bec4f`, merged into `main` on core 3.15.0
**Verdict:** correct, no changes needed.

## What was checked

- **The bug.** Clearing the flag on every profile and then writing `true` through a changeset that
  already shows `true` writes nothing. `force_change` fixes it.
- **Only the flag is written**, so a struct read earlier no longer overwrites newer details.
- **A profile deleted meanwhile** returns an error and the current default stays.

## Findings

None.

## Known limit (not a fault of this PR)

Two requests at the same moment can still leave a user with two default profiles: no unique index
holds the rule. One would need a new migration version that first repairs existing rows, as V2 did
for currencies.

## Runs

- Not run on this PR alone. After #96, #101, #103, #104, #98, #99, #100 and #102 were merged on
  core 3.15.0: 3,097 tests, 0 failures. With #106 and the fixes on top: 3,107 tests, 0 failures.
- No live provider was called, and no page was opened in a browser.
