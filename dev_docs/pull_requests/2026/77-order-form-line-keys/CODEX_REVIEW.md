# PR #77 review

Reviewed `6810c46` against `a30f9ae`. The PR preserves storefront-specific order line keys and uses the stored discount and tax terms when an operator changes an order.

| Severity | Finding | Effect |
| --- | --- | --- |
| BUG - HIGH | A description or name edit rebuilt every amount on that line and repriced the order. | Editing text could replace a quoted line total, change historical tax rounding, or fail because a legacy tax rate could not be inferred. |
| BUG - HIGH | The save handler read line inputs exclusively from blur events. | Submitting with Enter could save the previous price, quantity, or description. |
| BUG - HIGH | Invalid prices became zero and integer parsing accepted partial quantities. | A typing error could silently change the amount charged. |
| BUG - MEDIUM | The create form accepted a submitted status even though its status selector was disabled. | A new order could bypass the normal payment lifecycle. |

See [the fixes and regression coverage](FOLLOW_UP.md).
