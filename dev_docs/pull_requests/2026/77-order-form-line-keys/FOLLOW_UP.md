# PR #77 follow-up

- Text edits overlay only the changed fields. The form preserves quoted line totals, stored numeric representations, and order totals when pricing inputs stay the same.
- Save reads the submitted values for known rows and editable fields, including the focused input. Catalogue names remain read-only on both blur and submit.
- Changed amounts are parsed before persistence. Invalid prices and quantities leave the order intact and display an error. Existing fractional quantities survive edits to other fields.
- Order creation ignores a submitted status and uses the schema default. Existing orders continue through the usual transition checks.

The LiveView regression tests submit a description without blur on a quoted line, submit an invalid price, check preservation of legacy numeric values, and verify that a new order starts in draft.

The full suite ran 1,855 tests. Eight database setup queries were cancelled during the parallel run. All eight passed with `mix test --failed --max-cases 1`. The focused order-form suite also passed all 36 tests in a separate run.
