# PR #77 follow-up

- Text edits overlay only the changed fields. The form preserves quoted line totals, stored numeric representations, and order totals when pricing inputs stay the same.
- Save reads the submitted values for known rows and editable fields, including the focused input. Catalogue names remain read-only on both blur and submit.
- Changed amounts are parsed before persistence. Invalid prices and quantities leave the order intact and display an error. Existing fractional quantities survive edits to other fields.
- Order creation ignores a submitted status and uses the schema default. Existing orders continue through the usual transition checks.

The LiveView regression tests submit a description without blur on a quoted line, submit an invalid price, check preservation of legacy numeric values, and verify that a new order starts in draft.

The full suite ran 1,855 tests. Eight database setup queries were cancelled during the parallel run. All eight passed with `mix test --failed --max-cases 1`. The focused order-form suite also passed all 36 tests in a separate run.

## Mistral follow-up (see MISTRAL_REVIEW.md)

- The `save` event no longer crashes the LiveView on a forged submit: a missing or non-map `"order"` is a no-op catch-all clause, and the taken order fields are filtered to binaries, so a map/list value can neither reach `Map.take/2` nor the changeset-and-re-render that raised on it.
- `select_user` / `select_billing_profile` only match binary uuids and have no-op catch-alls, so a forged event can no longer crash the template's `to_string/1` or clear the selection and save the cleared `user_uuid` over the order's customer.
- Seven regression tests added to `order_form_line_keys_test.exs` (forged save shapes, map-valued edited fields, forged select events); the suite is now 43 tests, 0 failures.
- Full `mix test`: 1,862 tests, 0 failures. `mix precommit`: clean (compile `--warnings-as-errors`, format, credo `--strict`, dialyzer 3 known skips / 0 unnecessary, `deps.unlock --check-unused`, `hex.audit`).

## Claude follow-up (see CLAUDE_REVIEW.md)

- `select_user` takes only `""` or a valid uuid. A forged non-uuid string used to reach
  the profile query and crash the LiveView with `Ecto.Query.CastError`.
- `select_billing_profile` takes only a profile listed for the selected customer. A
  forged uuid of another customer's profile used to put their address on the order. The
  listed struct supplies the country, so the selection no longer queries the database.
- The duplicate `alias PhoenixKit.Utils.Routes` is gone.
- Two regression tests were added to `order_form_line_keys_test.exs`, which now has 45
  tests. Both fail without the fix.
- The core floor is raised to 3.11.0. The `PhoenixKitWeb.CSP` feature detection is
  gone, the `CoreCompat` entries and the pin test are updated, and so are the docs.
- Full `mix test`: 1864 tests, 0 failures, none excluded.
- `mix precommit`: clean.
