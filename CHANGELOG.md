# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## 0.33.0 - 2027-01-01

Charges, refunds and payment links that cannot be taken twice when a provider's answer is lost,
plan changes made from the subscription page, and events for renewals and status changes.
There is no new billing migration.

**Upgrading.**

- **Requires `phoenix_kit >= 3.15.0 and < 4.0.0`** (was `>= 3.14.1`). Update core together with
  this release (`mix deps.update phoenix_kit`).
- **Subscribe Stripe's webhook to `checkout.session.expired`.** It ends a wait for a session
  Stripe could not answer for; without it an admin has to.
- **More work can wait for an admin.** A charge, refund or checkout session whose outcome the
  provider cannot tell is held on its invoice, and the page says what to check. Nothing is charged
  or refunded again meanwhile.
- **Voiding can be refused** while a checkout on the invoice was paid through or cannot be closed
  (`:checkout_completed`, `{:checkout_not_closed, reason}`), or while a charge is under way.
- **A charge is refused inside the caller's own transaction**, where a rollback would lose the
  record of it.
- **A customer without a payment method is notified of each renewal invoice**. Nobody was
  told before, and dunning ended the subscription some days later.
- **Trials are limited to 365 days**, and a plan's billing interval cannot change while a
  subscription that is not cancelled is on it.
- **The default tax rate is read one way**: 0 to 100, with a comma or a dot. "24,5" used to be
  charged as 24%. A stored value that cannot be read is shown on the settings page, and an order
  that would take it is not saved.
- **Delayed payment methods (SEPA, ACH, Bacs) are not fully supported yet**; see the README before
  switching one on in the Stripe dashboard.

### Added

- **`Billing.user_has_feature?/2`, `Billing.user_features/1` and `Subscription.in_service?/2`**, to
  open a part of a product to subscribers. `Subscription.active?/1` looks at the status only, and
  says yes to a past-due subscription whose grace period is over.
- **Subscription events are sent**: `:subscription_renewed` and `:subscription_status_changed` were
  declared and never broadcast. Each goes out once, after the commit. The `Events` moduledoc says
  what each one means.
- `update_order/3` takes `:expected_currency` and writes nothing when the stored order is in another.

### Changed

- **A subscription's plan can be changed from its page**, at the price shown there; when the price
  or interval changed meanwhile, the page shows the new one and asks again. A paid period moves by
  the length its invoice was made for.
- **One payment link at a time.** A live link is handed out again, and the provider is asked about
  earlier ones before a new one is made.
- The EveryPay account currency is a menu of the site's currencies, and the PayPal card says it has
  no pay button.
- Lists, dialogs, badges and dates use core's components.

### Fixed

**Charges**

- **A charge with no clear answer is no longer retried as a new one.** At Stripe the same request is
  repeated under the same key for 23 hours; elsewhere, or after that, an admin is asked. Before, the
  next day's retry could take the money twice.
- **A process that dies in the middle of a charge no longer leads to a second charge**, and a charge
  that was taken but could not be recorded stays on its invoice.
- **A billing job no longer writes over a subscription that changed while the provider was asked.**
- **A period whose invoice was fully refunded is not billed again.**
- **A subscription set to cancel is not charged**, and a payment that lands for an ended one is
  reported to admins.
- Dunning queues one next day, not two or none.

**Refunds**

- **A refund whose answer was lost is not made a second time.** Further refunds wait until its outcome
  is known, and the ledger is asked before one is sent. Razorpay now gets the idempotency key.
- A refund that was made and not booked can be confirmed as such.

**Checkout**

- **A payment page left open is closed when the invoice is paid another way**, Razorpay payment links
  included, so a customer cannot pay twice.

**Orders, plans and currencies**

- **Saving an order no longer changes its currency** when that currency was disabled, or when another
  admin changed it meanwhile; the subscription type form had the same fault.
- **Saving a billing profile with no country no longer stores EE**, which sets the tax of new orders.
  A customer cannot take the country off a profile.
- An order's exchange rate and base total follow its new total or currency.
- A rate refresh that overlaps a change of the base currency writes nothing, and the two no longer
  deadlock. The default currency cannot be disabled.
- **Setting the default billing profile again no longer leaves the user with none.**
- **The first invoice number of a year** no longer counts invoices with other prefixes.

**Admin pages**

- **Extend, Cancel, Pause and the edit form refuse to act on a subscription that changed since the page
  was opened**, and show what is stored.
- A plan cannot be deleted while a sign-up or a plan change is taking it.
- A hand-edited address, a grace period or a price that is not a number no longer crashes a page or a
  job. A ticked trial with no days is refused; it used to charge at once.

**Logs and hosts**

- **Provider replies no longer reach the log** or the failed-payment notification. They hold what the
  buyer typed.
- **`mix phoenix_kit.update` no longer takes an unreadable database for a missing installation.** The migration version is read through core's `ModuleChain`, which raises when it cannot read it. A failed read used to count as "not installed", which could produce a migration whose rollback drops the module's tables.
- **Billing jobs are queued on a host whose Oban tables are older than Oban's schema version 14.** The insert named a job state such a schema does not have and was refused.

## 0.32.0 - 2026-12-28

Payments that cannot be booked safely are held for an admin instead of being booked or dropped,
a charge that may have gone through is no longer retried blindly (PR #80), an order placed
without an account can be given to a user (PR #78), and the invoice dialogs, dashboard revenue
and admin pages are fixed (PR #79). PhoenixKit core 3.14.1 is now the minimum.

**Upgrading.**

- **Requires `phoenix_kit >= 3.14.1`** (was `>= 3.11.0`). A host on an older core has to upgrade
  core first. There is no new billing migration.
- **`jason` is no longer a dependency of billing**, which uses Elixir's own `JSON`. A host that
  calls `Jason` itself should list it in its own `mix.exs`.
- **PayPal gets no pay button.** Its hosted checkout was never finished (approved orders are not
  captured), so `create_checkout_session/3` returns `{:error, :not_supported}` for it. Charges of
  a saved PayPal method are unchanged.
- **`create_subscription/2` has new errors.** `{:error, {:first_charge_retrying, reason}}` and
  `{:error, {:payment_uncertain, reason}}` mean the subscription **was created** and is past due:
  do not call it again. Before, any failed first charge ended the subscription. A refusal still
  does.
- **Razorpay charge errors are tagged.** `{:not_charged, message}` is a refused charge (a first
  charge ends the subscription, a renewal goes to dunning) and `{:charge_not_attempted, reason}`
  one that never reached the card (dunning either way). They were a bare message or
  `:request_failed`; `PhoenixKitBilling.Errors.message/1` renders both.
- **Subscribe Stripe's webhook to `checkout.session.async_payment_succeeded` and
  `checkout.session.async_payment_failed`** if you accept delayed methods (SEPA Debit, ACH, Bacs).
  A session completed unpaid is no longer booked as paid; these events settle it.
- **Invoices become overdue.** The daily renewal run now marks sent invoices past their due date,
  so the first run after the upgrade may move many at once. No email goes out.
- **Dashboard figures changed.** `get_dashboard_stats/0`'s `:total_paid_revenue` and
  `:pending_revenue` are the base currency's only, and count money received and money still owed
  rather than invoice totals.
- **Receipt, credit note and payment confirmation emails carry no link** when sent from the admin
  page: the pages they linked to refuse a customer. A template of your own that uses
  `{{receipt_url}}`, `{{credit_note_url}}` or `{{payment_url}}` should allow for an empty value.
- **Order event subscribers:** `assign_order_user/3` sends `:order_updated` for orders in any
  status.

### Added

- **Giving an order to a user.** `assign_order_user/3` gives an order without a user to one,
  whatever its status, together with its userless invoices, payments and refunds. *Assign to user*
  on the admin order page does the same.
- **Held payments.** A provider payment in another currency than the invoice's, a second payment
  on a paid invoice, and one for more than is left are kept on the invoice
  (`Invoice.unbooked_payments/1`) and the admins are alerted. The invoice page lists them with
  **Mark as dealt with** (`resolve_unbooked_payment/3`). Nothing is refunded automatically. While
  one of the wrong currency or amount is open, the invoice takes no other payment, and dunning
  neither charges the card nor ends the subscription.
- **Uncertain charges.** On PayPal, Razorpay and EveryPay, which honour no idempotency key, a
  charge that ends without a clear answer marks the invoice, alerts the admins and stops
  dunning: nothing charges the card and nothing ends the subscription while the mark is on.
  An admin who checked the provider clears it (`confirm_no_payment_taken/1`), which queues a
  retry.
- **EveryPay account currency** (`billing_everypay_account_currency`, optional): EveryPay is not
  offered for, and refuses, an invoice in another currency.
- **Clear credentials** on each provider's card deletes the stored keys and switches it off.
- `Providers.hosted_checkout?/1`, `supports_currency?/2`, `list_checkout_providers/0`,
  `list_checkout_providers_for/1` and `closes_checkout?/1`; `count_subscriptions_by_status/0`;
  `resume_starts_new_period?/1`; `:paid_revenue_by_currency` and `:pending_revenue_by_currency`
  in `get_dashboard_stats/0`.

### Changed

- **Resuming a subscription paused past its period end** starts a new period: one full interval is
  charged at the next daily run, and the next billing date counts from the resume. The Resume
  button says so first. It is refused (`:period_invoice_open`) while the old period's invoice is
  open. A subscription that lapsed is charged once, not once per missed interval.
- **A first charge that fails without a refusal** (a timeout, a provider error) leaves the
  subscription past due for dunning instead of ending it.
- A provider credential left blank on save keeps the stored value.
- A plan with paused subscriptions can no longer be deleted.
- An invoice email links to the signed payment page for account holders too, not only guests.
- Making another currency the base currency asks for confirmation.

### Fixed

- **Razorpay:** a renewal records its payment id, so its own webhook is not taken for a second
  payment. Two events about one payment no longer share an event id, which dropped the second.
- **Stripe:** a card saved through a setup session is stored for its user;
  `create_setup_session/3` works. An Adaptive Pricing session is booked in the invoice's currency.
  A checkout whose delayed payment failed is closed on the invoice, so the customer can start
  another and the invoice can be voided.
- **EveryPay:** a malformed payment reference in the unsigned callback is refused before it
  reaches a request made with the shop's credentials.
- A payment that settles an invoice through a webhook sends the receipt.
- `start_order_payment/2` opens no invoice for a provider that cannot take the payment, and does
  not send a buyer back to pay while a payment is under review.
- `create_order/2`, `create_order/1` and `create_billing_profile/2` accept atom keys.
- An order transition from a stale struct is broadcast to the order's current buyer.
- The receipt of a partly refunded invoice no longer reads as fully refunded, and shows the amount
  first paid.
- The refund dialog's maximum is what the provider can still refund. The Void dialog says what
  happens to an open checkout.
- Error messages on the invoice page are readable and translated instead of raw terms.
- Blank general settings are refused, and a blank stored prefix or due days falls back to the
  default instead of crashing the page.
- The order form: no country tax while tax is off, a missing customer is reported, and the chosen
  customer is listed however old the account.
- The subscription form reads the trial days typed in. The subscription list's cards count every
  subscription, whatever the filter. Empty lists offer *Clear Filters*.
- Webhook logs carry ids only, not the customer's email.

## 0.31.0 - 2026-12-06

The admin order form keeps everything a stored order line carries when it saves, and prices a
change on the order's own terms (PR #77). PhoenixKit core 3.11.0 is now the minimum.

**Upgrading.**

- **Requires `phoenix_kit >= 3.11.0`** (was `>= 3.5.0`). Billing now calls core's
  `PhoenixKitWeb.CSP` directly. A host on an older core has to upgrade core first.

### Changed

- **Core floor 3.11.0.** The print pages' style nonce (`PhoenixKitBilling.Web.CSP.nonce/1`)
  and the public payment page's `live_session` use core's `PhoenixKitWeb.CSP` without
  checking that it exists first. `CoreCompat` lists the three functions.
- **Order edits keep the stored line.** Saving the form writes back what a stored line holds
  beyond its four inputs: type, catalogue item, chosen options, tax and shipping flags.
  A line whose inputs did not change is saved exactly as it was stored, quoted total
  included. Changing only a name or description leaves the order's totals alone.
- **Changed amounts are priced on the order's own terms:** its stored tax rate and discount,
  with shipping lines untaxed and undiscounted, the way the storefront prices them. Changing
  the billing profile of a stored order no longer changes its tax rate. An order that stored
  its tax but a rate of 0 has the rate read back from its stored amounts. Where those give
  none, its lines cannot be changed in the form.
- A line sold from the catalogue cannot be renamed in the form. A new unit price turns off
  `price_on_request` and `pay_on_delivery`.

### Fixed

- The order form saves what is in the inputs when it is submitted with Enter before the
  field loses focus.
- An invalid price or quantity no longer becomes 0 or a truncated number. The order is not
  saved, and the form says why. A stored fractional quantity survives edits to other fields.
- A total that the order's discount would push below zero is reported, not silently refused.
- A new order always starts as `draft`. The submitted status is ignored, since its select
  is disabled.
- The save takes only the form's own fields from the client: currency, status and the two
  kinds of notes.
- A row added after a removal no longer shares its id with a row that is still there. The
  two were edited as one.
- Forged form events can no longer crash the order form or change the order. These are a
  save without the form's shape, a non-uuid customer, and a billing profile that is not
  the selected customer's.

## 0.30.0 - 2026-11-29

Refunds now move money at the payment provider, a refund the provider fails later is put back,
voiding an invoice closes its open checkout first, and an invoice can be sent to a payer without
an account, who pays it through a signed link (PR #76). The module works under a nonce-based
Content-Security-Policy (issue #75). The status badges are translated (PR #74). The core
requirement is unchanged (`>= 3.5.0 and < 4.0.0`).

**Upgrading.**

- **The module now ships JavaScript.** The Print button of the printable documents and the Copy
  buttons of the webhook URLs work only when the host loads `phoenix_kit_modules.js`, which
  PhoenixKit's `:phoenix_kit_js_sources` compiler builds and the installer adds to the root
  layout. A host that never set that up has to (`mix phoenix_kit.update`).
- **The renewal cron is declared by billing** (`oban_crons/0`), and `mix phoenix_kit.update`
  writes it into the host's crontab. A host that copied the entry into its Oban config by hand
  should remove its copy: two entries run the batch twice (harmless, but pointless).
- **`void_invoice/3` can now be refused** while the invoice has an open checkout session:
  `{:error, :checkout_completed}` when the customer paid through it,
  `{:error, {:checkout_not_closed, reason}}` when the provider cannot be reached, and
  `{:error, :checkout_reopened}` after three rounds of new sessions. Pass
  `close_checkout: false` for the old behaviour.
- **A currency with more than two decimal places** (BHD, KWD, ...) is refused for new invoices,
  for a draft moved to it and for provider refunds (`:currency_too_precise`): the ledger's
  amounts are `numeric(15,2)`.
- **Invoice event handlers need a catch-all clause.** Events are added over time, and one with
  no clause fails its job.
- **The payment link's token is in its URL.** Add `"token"` to the host's
  `:filter_parameters` to keep it out of the request log (README, "Guest invoices").

### Added

- **Refunds at the provider.** `refund_at_provider/3` refunds the invoice's provider payments
  (newest first) through `Providers.create_refund/4` with an idempotency key, then books each
  refund under its own id. The webhook's running total and this path never book the same money
  twice. The admin refund dialog uses it for a provider payment, with one idempotency key per
  opening and amount, and "Already refunded at the provider - only record it" (with an optional
  provider refund id) to book a refund made elsewhere.
- **Failed refunds are put back.** A refund the provider reports as failed later is reversed by
  `reverse_failed_refund/2`: a reversal row, the refund row marked, a void it caused undone,
  and the failure listed on the admin invoice page. On Stripe the ledger is then booked to the
  charge's refunded total, read back through the new optional provider callback
  `refunded_total/1`.
- **Guest invoices and payment links.** `create_guest_invoice/2` makes an invoice with no user
  (details in `billing_details`). `invoice_pay_url/1` signs a link to the public payment page
  `/billing/pay/:token`, which shows the invoice, opens the provider's hosted checkout and
  follows the payment live. `revoke_invoice_pay_links/1` (the admin page's **New link**) stops
  one invoice's links. A guest's invoice email links to the page.
- **Closing checkout sessions.** A void closes the invoice's open checkout session first
  (optional provider callback `expire_checkout_session/1`), and "Void anyway" on the admin page
  voids when the provider cannot be reached. A new session closes the one it replaces, and a
  refund that voids a part-paid invoice closes its session.
- **A per-invoice PubSub topic** (`Events.subscribe_invoice/1`,
  `phoenix_kit:billing:invoices:invoice:<uuid>`) and the optional `InvoiceEventHandler`
  behaviour for durable invoice-event handlers.
- **`oban_crons/0`** declares the daily subscription renewal run.
- `test/phoenix_kit_billing/web/csp_inline_tags_test.exs` fails on an inline `<script>`/`<style>`
  without the nonce and on an inline event handler in `lib/` or the JS file. The JS file's own
  tests (`test/js/`) run under `mix test`.

### Changed

- **No inline event handlers.** The Print button (`onclick="window.print()"`) and the four
  webhook-URL copy buttons of Settings → Billing → Providers now carry `data-pkb-print` and
  `data-pkb-copy`, handled by one delegated click listener in the new
  `priv/static/assets/phoenix_kit_billing.js` (`js_sources/0`, global `PhoenixKitBillingHooks`,
  no hooks). The copy button no longer builds JavaScript from the URL.
- **The five inline `<style>` tags of the printable documents carry the host's nonce**
  (`PhoenixKitBilling.Web.CSP.nonce/1`, which reads core's `PhoenixKitWeb.CSP` when the installed
  core has it and renders no attribute otherwise).
- **A refund recorded by hand counts once**, through `paid_amount`, not against every provider
  payment of its method, so an invoice paid in two Stripe payments can be refunded in full at
  the provider.
- **A refund amount finer than the invoice's currency** (5.005 EUR) is refused.
- The order and invoice status badges and the billing profile type are translated on the
  customer and admin pages, the order badge has its own msgid context, and the badges tolerate
  atoms, booleans and `nil` (PR #74).

### Fixed

- A Stripe refund retried after a lost answer, with the refund webhook booked between the
  attempts, was booked twice. A refund Stripe answers with `Idempotent-Replayed` is now booked
  up to the charge's running total.
- PayPal refunds sent a new random `PayPal-Request-Id` on every request, so a retry after a lost
  answer refunded the payer twice. The idempotency key is now sent as the request id.
- The public payment page showed what a provider answered when a checkout could not be started
  (API error messages, request log URLs) to anyone holding the link. It now shows a generic
  message and logs the reason. A link revoked or expired while the page is open now shows as
  invalid instead of keeping the invoice on screen.
- The legacy `PhoenixKit.Modules.Billing` namespace did not delegate `js_sources/0`, so a host
  registered under it got no billing JavaScript.
- Billing's own invoice metadata keys given as atoms (`%{voided_by_refund: ...}`) were kept on
  an edit, which could forge the refund-void trail on a new invoice.
- `Errors.message/1` has a message for `:already_recorded`, and a full refund with nothing left
  paid is refused (`:already_refunded`) instead of reporting success with no refund.
- A refund already in the ledger is no longer logged a second time in the activity log.
- An `:invoice_link_secret` shorter than 32 bytes was ignored without a word; a warning is now
  logged.

## 0.29.1 - 2026-11-24

PR #73. German and French translations for the account menu's billing tabs ("My Orders", "Billing
Profiles") and the customer pages behind them (order list, billing profiles, profile form) — 44
customer-visible strings whose `msgstr` was empty in the `de` and `fr` catalogs. Shared msgids
also translate the matching admin screens and invoice/receipt wording in those locales. No code
change.

## 0.29.0 - 2026-11-23

A cancelled order can be reinstated. Moving an order to the trash can record why, and
trashing or restoring an order now moves its revision, so an external system picks the
change up.

**Upgrading.** No migration, and the core requirement is unchanged
(`>= 3.5.0 and < 4.0.0`). Read "Changes that can break a caller" below. An
`OrderEvents` handler with no catch-all clause has to get one before deploying.

### Added

- **`reinstate_order/3` and *Reinstate order* on the admin order page** (under
  `billing.manage_orders`, with an optional reason). It takes a `cancelled` order
  back to the status it was cancelled from (`metadata["cancelled_from"]`, or `pending`
  for an order cancelled before that was recorded), clears `cancelled_at` and moves the
  revision on. The trail goes to `metadata["reinstated"]` (`status`, `reason`,
  `by_uuid`, `at`). A reason is also appended to `internal_notes` as
  `Reinstated <date>: <reason>`. If one of the order's invoices was paid while it was
  cancelled, the order is confirmed and marked paid in the same transaction. A
  payment or refund of that invoice that runs at the same time waits for the
  reinstate. An order that is not cancelled is `:order_not_reinstatable` (`refunded`
  stays final). An order in the trash is `:order_trashed` and has to be restored first.
  Also delegated from `PhoenixKit.Modules.Billing`.
- `Order.reinstated_status/1` and `Order.reinstate_changeset/3`.
- A durable `OrderEvents` `:reinstated` event and an `{:order_reinstated, order}`
  PubSub broadcast on the order topics, the per-user topic included.
- `trash_order/2` takes an optional `:reason`, appended to `internal_notes` as
  `Trashed <date>: <reason>` in the same write. The admin's *Move to trash* still asks
  for no reason.
- An `Errors` message for `:order_not_reinstatable`, translated in every shipped
  locale.

### Changed

Changes that can break a caller:

- **`OrderEvents` handlers get a new event, `:reinstated`.** A
  `handle_order_event/2` with no clause for it fails its job. Each handler needs a
  catch-all clause, because new events will keep being added.
- **(order uuid, event) no longer identifies a single occurrence.** If an order is
  cancelled, reinstated and then cancelled again, `:cancelled` fires twice. A handler
  that deduplicated on the order's uuid and the event has to make its effect
  idempotent against the order's status instead.
- **Trashing and restoring an order move its revision.** `trashed_at` is now a
  revision field, so an external system that syncs on the revision picks the order up
  again (an ERP marks its document for deletion). `updated_at` is still not touched.
- A PubSub subscriber with a strict `handle_info/2` on the order topics needs a
  catch-all clause for `{:order_reinstated, order}`.

## 0.28.0 - 2026-11-15

A subscriber who pays by invoice instead of a card stays subscribed: paying the
period's invoice moves the subscription on to its next period. Core 3.5.0 is now the
floor.

**Upgrading.** Needs core 3.5.0 or later: update core first if the host is on 3.4.
Billing has no migration. Dunning jobs queued before the upgrade still run.

### Fixed

- **A subscription paid by invoice moves on to its next period.** Without a saved
  payment method (a subscriber paying by bank transfer), a renewal leaves the period's
  invoice open and the subscription past due. Marking that invoice paid, or recording
  its payment by hand, left the subscription past due until the grace period ran out
  and dunning cancelled it, paid: dunning skipped the charge path for a subscription
  with no card, so it never found the invoice paid. Dunning now runs that path without
  a card, which starts the next period when the invoice is paid and waits for the next
  day as before when it is not, counting no attempt. Paying the period's invoice in full
  outside a charge (*Mark paid*, a payment recorded by hand, or a provider webhook) also
  queues a retry at once, so the subscription is active again within seconds; that retry
  is not dropped next to the one scheduled for the next day. If that run cannot move the
  period on, it still schedules the next day, including while it is the job Oban is
  running. A part payment queues none, and neither does paying an invoice of another
  period, or a payment made inside the caller's own transaction: there the scheduled
  retry moves the subscription on. Failing to queue that retry is logged and never turns
  the committed payment into an error.
- **A period paid by bank transfer is not cancelled at the last retry.** Dunning
  checked the attempts and the grace period before anything else, so a subscription
  whose last card retry was due ended even though its invoice had been marked paid.
  A paid period now moves on first.

### Changed

Changes that can break a caller:

- **Requires `phoenix_kit >= 3.5.0 and < 4.0.0`** (was `>= 3.4.0`), the ecosystem-wide
  minimum core. A host on core 3.4 updates core first. Billing has no migration.

Other changes:

- Dunning for a subscription without a card takes the charge path, which makes the
  period's invoice when it has none, as it does for a card. So if that invoice is
  voided, the next retry issues a new one.
- A dunning job belongs to the period it was queued for (`period_end` in its args) and
  does nothing once the subscription has moved to another period, so a delayed retry
  cannot charge a later period off its schedule. A job without `period_end`, such as
  one queued before this release or by hand, runs as before.
- A card attached while a no-card retry runs is charged like any card retry: a decline
  counts an attempt, and a charge the ledger refused is not retried.

## 0.27.0 - 2026-11-06

Subscriptions pay in advance, at the price they started on, with the tax inside that
price. Marking an order paid no longer passes over an invoice that can still be paid.
Core 3.4.0 is now the floor.

**Upgrading.** Needs core 3.4.0: run `mix phoenix_kit.update`, for core's V228 and its
new `phoenix_kit.js`. Billing itself has no migration. Read "Changes that can break a
caller" below. A subscriber whose plan got dearer since signing up goes back to the
stored price at the next renewal: to keep them on the current one, use *Apply price to
subscribers* once after deploying. Subscriptions already running keep their dates,
trials included: only a new subscription starts on the new timing.

### Added

- **`apply_plan_price/1`, and *Apply price to subscribers* on the Subscription Types
  page.** Editing a plan changes what new subscribers pay; this is the deliberate step
  that moves the running subscriptions of the plan to its current price, name and
  currency, from their next period. It returns how many changed and sends the
  subscribers nothing, so tell them first. An invoice already made keeps its amount.
- `tax_rate_for/1`: the standard VAT rate of a billing profile's country, or the default
  rate without a profile, and zero while tax is off.
- `Invoice.split_included_tax/2`: an amount with the tax inside it, as `{net, tax}`.
- `Workers.SubscriptionCharge.first_charge/1` and `mark_past_due/1`.
- An `Errors` message for `{:charged_not_recorded, reason}`.

### Changed

Changes that can break a caller:

- **Requires `phoenix_kit >= 3.4.0 and < 4.0.0`** (was `>= 2.65.0`). No API of 3.4.0
  needs it: it is the core this release is built and tested against. A host on an older
  core updates core first.
- **`create_subscription/2` charges a plan with no trial, there and then.** A host that
  takes the first payment itself and then calls this would charge twice: use
  `trial_days:` to start a subscription without a charge. It now needs a
  `:payment_method_uuid` (`:no_payment_method`, nothing created) and refuses to run in a
  transaction, whose rollback would lose the record of the payment (`:in_transaction`).
  A declined charge returns the reason: the subscription did not start, and stays
  cancelled with its invoice void as the record of the attempt. A charge the ledger
  refuses returns `{:charged_not_recorded, reason}` and leaves it past due, for an
  operator. `subscription_created` goes out once the subscription is paid.
- **Renewals bill `subscription.price`, `currency` and `plan_name`, not the plan's.**
  Editing a plan no longer reprices its subscribers.
- `change_subscription_type/3` moves the stored price, name and currency along with the
  plan, from the next period. It refuses a plan that does not exist
  (`:subscription_type_not_found`), which used to raise or clear the plan.
- `mark_order_paid/2` refuses an order with a draft, sent or overdue invoice outside the
  trash (`:order_has_open_invoices`). It records no payment, so the invoice could still
  be paid and the money would be missing from the ledger. `mark_invoice_paid/2` settles
  such an order. A paid invoice does not count, and neither does one that is void.

Other changes:

- A plan's price has the tax inside it. With tax on, a subscription's invoice shows the
  net and the tax and the card is charged the same. A renewal invoice used to show no
  tax. An order still adds its tax on top.
- A trial's period is the trial, so it is charged when it ends instead of a whole period
  later, and the daily run leaves it alone until then instead of charging up to a day
  early. Other subscriptions are still picked up 24 hours ahead.
- A subscription's invoice carries the buyer's details from its billing profile, and its
  notes read "Subscription: <name>", as the first one is no renewal.
- The subscription list and detail pages show what the subscription pays, not what the
  plan costs now.
- The new subscription form says when the card will be charged, and its button disables
  itself while saving, as a second click would charge again. The plan form says that the
  price includes tax.

### Fixed

- A subscription could be used for a whole period and cancelled without ever paying: no
  plan took a first payment, and cancelling takes no final one.
- `Order.get_country_tax_rate/1`, `calculate_totals_for_country/3` and the order form
  raised on a VAT rate with a fraction, like Finland's 25.5%. Core's
  `CountryData.get_standard_vat_rate/1` hands it to `Decimal.new/1`, so billing no longer
  calls it.
- A free plan went to the provider for a charge of nothing, which is refused, and ended
  up past due and cancelled. It now moves to its next period with no invoice.

## 0.26.0 - 2026-11-05

Subscriptions are charged through one invoice per period, so dunning reaches the
ledger and a retry cannot bill a period twice. EveryPay's partial refunds reach the
ledger. An order's amount and an invoice holding money can no longer be changed in
a way that strands the payment.

**Upgrading.** No migration. Read "Changes that can break a caller" below. A
subscription already past due has an invoice with no `subscription_uuid`, so dunning
makes a new invoice for the period, and the old one has to be voided by hand.

### Added

- **`Workers.SubscriptionCharge`**, what the renewal and dunning workers share. A
  period has one invoice, found by `subscription_uuid` and `metadata["period_end"]`
  and committed before the provider call. A retry finds it, and a period paid some
  other way is not charged again.
- **`:idempotency_key` on `charge_payment_method/3`.** Stripe honours it; the other
  providers ignore it. A retry after a crash repeats the key, and a decline moves it
  on, or Stripe would replay the decline.
- `Errors` messages for `:in_transaction`, `:lock_timeout`, `:nothing_to_pay` and
  `:order_not_found`, the refusals of `start_order_payment/2` that read as
  "Unexpected error".

### Changed

Changes that can break a caller:

- `update_order/2` refuses a new total or currency while the order has an invoice
  that is neither void nor in the trash (`:order_amount_invoiced`). A settled invoice
  settles its order, so the order would be paid for an amount nobody billed. Void or
  trash the invoice first. `start_order_payment/2` still refuses such a row left over
  from before (`:invoice_out_of_date`).
- `void_invoice/3` refuses an invoice that holds money (`:invoice_has_payments`).
  Refund it first: the refund that takes it to zero voids it.
- `pause_subscription/1` takes only an active or trialing subscription
  (`:subscription_not_pausable`), so a pause cannot switch dunning off.
- `resume_subscription/1` takes only a paused subscription or a pending cancellation
  (`:subscription_not_resumable`), so a cancelled subscription does not come back
  without a payment. Both functions decide on the locked row, and return `:not_found`
  for a subscription that is gone.

Other changes:

- `mark_invoice_paid/2` moves the linked order in its own transaction, as
  `record_payment/3` does. After the commit, a crash left a paid invoice on an unpaid
  order with no order event.
- A subscription that ends unpaid has its open invoice voided: nothing is owed for a
  period that was not given. An invoice with money on it is left for an operator.
- The next period starts where the last one ended; `current_period_start` used to
  stay at the first period.
- The renewal and dunning workers name the invoice to the provider as `:invoice_uuid`.
  It went under `metadata:`, where Stripe does not read it, so `payment_intent.succeeded`
  could not find a renewal's invoice, and EveryPay used the payment method as the
  `order_reference`.

### Fixed

- **Dunning took money with no record.** A retry charged the plan price with no
  invoice and no ledger row, and left the renewal's invoice open. It now pays that
  invoice.
- **One decline could cancel a subscription.** A declined dunning retry failed its
  job, so Oban retried it within seconds and each try used up an attempt. A decline
  now waits for the next day.
- **A subscription stayed `past_due` for good** after its last attempt, as nothing
  was scheduled to end it, and `active?/1` counts that as in service.
- **`cancel_at_period_end` never ended a subscription.** The daily query excluded
  those rows, so the cancellation in the worker was never reached.
- **A charge the ledger refused was charged again.** The refusal aborted the
  renewal's transaction, the job crashed and Oban retried it. Such a charge is now
  logged, reported to the admins and not retried.
- **The invoice counter was held across the provider call**, so every invoice create
  waited for a renewal's charge to finish. (PR #59)
- **EveryPay lost partial refunds.** The event id was `reference:state`, so a second
  partial refund was dropped as a duplicate. The id now carries the running total,
  and the sum of the refund list is reconciled like Stripe's.
- The "Resume" button that takes back a pending cancellation did nothing, and would
  have turned a trial into `active`.
- A payment event that waits out the recording of its own charge is answered as
  already paid, not reported to the admins as a failed payment.
- The invoice page's Fully Refunded mark compared refunds to the total, not to what
  was paid.
- The `InvoiceEvents` docs said a handler could key on `event_uuid`, which it is not
  handed.

## 0.25.0 - 2026-11-05

Durable order events (issue #68), one call to start an order's payment (PR #64),
a trash for orders and draft invoices (PR #66), a void and cancel trail with
changes decided on the locked row (PR #65), Stripe Checkout refunds and amounts
(PRs #62 and #64), a `require_phone` option (PR #63) and the migration chain on
a fresh core 3.x database (PR #67).

**Upgrading.** Run `mix phoenix_kit.update` and apply migration V8 before the new
code takes traffic: every read of an order or invoice needs its columns. The same
task adds the `billing` queue to a host that does not list it, and
`mix phoenix_kit.doctor` confirms it. `ecto_sql` is now `~> 3.13`. Read "Changes
that can break a caller" below.

### Added

- **Durable order events.** `PhoenixKitBilling.OrderEvents` delivers `:paid`,
  `:refunded` and `:cancelled` to other modules, mirroring `InvoiceEvents`, so an
  order paid without an invoice no longer reaches them only by a PubSub broadcast.
  One Oban job per event and handler is enqueued in the transaction that changes
  the status and delivered at least once, with the order re-read. A handler
  implements `handle_order_event/2`, returning `:ok` or `{:error, term()}`, and is
  found through `billing_order_event_handlers/0` on a module or the
  `:order_event_handlers` config. It is not handed an event id: key idempotency on
  the order's uuid and the event, as an order reaches each status once. An order
  paid through its invoice fires both `:paid` events, and a partial refund fires
  no order event. (#68)
- **`oban_queues/0` declares the `billing` queue** (`billing: 10`). It was only a
  manual install step, and Oban never runs a queue the node does not list, so
  renewals, dunning and the durable events could wait forever with no error. (#68)
- **`PhoenixKitBilling.start_order_payment/2`** opens an order's invoice and
  checkout session in one call under a per-order lock, so a double click cannot
  create two invoices, and returns `{:ok, %{invoice: invoice, url: url}}`. It
  reuses a recent session for the same provider and amount, must be called outside
  a transaction, and needs session pooling (no PgBouncer transaction mode). An open
  invoice that no longer matches its order is refused with `:invoice_out_of_date`:
  void it, and the next start makes a new one. (PR #64)
- **A trash for orders and draft invoices** (migration V8): `trash_order/2`,
  `restore_order/2`, `trash_invoice/2` and `restore_invoice/2`, with a Trash tab on
  the lists and Move to trash and Restore on the detail pages. Only a `draft` or
  `cancelled` order without an open invoice, or a `draft` invoice that was never
  sent, can be trashed. The status does not change, the number stays used, and
  nothing purges the trash. A trashed record refuses every change with
  `:order_trashed` or `:invoice_trashed`. (PR #66)
- **A void and cancel trail.** `void_invoice/3` stores reason, actor and time under
  `metadata["void"]`, and `cancel_order/3` records `metadata["cancelled_from"]` and
  `metadata["cancelled_by_uuid"]`. Void and Cancel open a modal for an optional reason, and a
  void invoice shows a VOID mark, on the printout without the reason. (PR #65)
- **`require_phone`** on `BillingProfile.fields_changeset/3` and
  `billing_profile_fields/1`, default `false`, next to `require_email` and
  `require_address`. (PR #63)

### Changed

Changes that can break a caller:

- `Order.changeset/2` no longer cancels an order and moves a stored order forward
  only. Only `cancel_order/3` writes the cancellation trail. (PR #65)
- `update_order/2` decides on the stored row under its lock, so a stale struct
  cannot undo a cancellation: `:order_not_editable`, or `:not_found` for an order
  that is gone. (PR #65)
- `update_invoice/2` and `Invoice.changeset/2` no longer change the status of a
  stored invoice. (PR #65)
- `delete_order/1` refuses an order that has an invoice (`:order_has_invoices`), and
  returns `:not_found` for an order that is gone. (PR #65)
- `void_invoice/3` leaves `notes` alone, so the reason no longer prints on the
  invoice and is capped at 500 characters, as is a cancel reason. It returns and
  broadcasts the invoice with `:order` and `:user` loaded. (PR #65)
- `cancel_order/3` appends its reason to `internal_notes` as a dated line instead of
  replacing them. (PR #65)
- `record_payment/3` and `mark_invoice_paid/2` re-check that the invoice is payable
  under its lock, returning `:not_payable` and `:invoice_not_payable`. (PR #65)
- Refusals found on the locked row are returned as values, not rolled back, so a
  transaction the caller holds stays usable. `:invoice_not_found` replaces a raise
  for a deleted invoice. (PR #65)
- Listings, counts, the dashboard, a customer's orders and `get_order_by_uuid/2`
  leave the trash out; `trashed: :only | :include` brings it back on the listings.
  (PR #66)
- The order and invoice topics carry `{:order_trashed, order}`,
  `{:order_restored, order}`, `{:invoice_trashed, invoice}` and
  `{:invoice_restored, invoice}`: a subscriber with a strict `handle_info/2` needs a
  catch-all clause. (PR #66)
- `ecto_sql` raised to `~> 3.13`.

Other changes:

- A host that records its own Stripe refund should pass `payment_method: "stripe"`
  to `record_refund/3`. The webhook that follows counts only refunds of the
  payment's own method, so one left on the default `"bank"` is recorded twice.
  (PR #62)
- Free-text void and cancel reasons no longer reach the activity log, as its PII
  rule requires; they stay on the invoice and the order.

### Fixed

- **Stripe Checkout refunds.** A refund made in the Stripe dashboard was
  acknowledged and never applied, because the payment is recorded under its
  PaymentIntent id while `charge.refunded` names the charge. It is now found by
  either id, and rows already stored match without a data migration. A second
  refund on one charge is no longer recorded as the running total, a refund without
  an id no longer borrows the charge id, and `Stripe.create_refund/3` sends a `pi_…`
  id as `payment_intent`. A refund that matches no payment is logged and noted on
  the webhook event. (PR #62)
- **Stripe Checkout charged the wrong amount** for an invoice with tax, a discount
  or a part payment, as the session was built from the line items alone. A session
  that does not match the amount due is now a single line for that amount. (PR #64)
- **A webhook payment for a void invoice** was retried to the limit and visible only
  in a log line. Nothing is booked now: the charge is kept on the invoice's void
  trail, the admins are told, and the retries stop. (PR #65)
- `send_invoice/2`, `update_invoice/2`, `delete_order/1`, `void_invoice/3` and
  `create_checkout_session/3` decide on the locked row, so a void committed in
  between is no longer overwritten. (PR #65)
- The chain no longer fails on a fresh core 3.x database for a host migration file
  pinned below V6, and `Migrations.up/1` never lowers the marker. (PR #67)
- A blank number on `update_order/2` or `update_invoice/2` returns a changeset
  instead of raising `not_null_violation`.
- The legacy `PhoenixKit.Modules.Billing` namespace has delegates for the trash and
  void functions.
- 87 strings that rendered in English in every locale, mostly the `Errors` catalogue
  and invoice flashes, are in the `.pot` and translated into `et`, `ru` and `uk`. The
  trial badge on the subscription types page uses the right plural form.

## 0.24.0 - 2026-10-27

### Added

- **The module supplies the manifest of its 11 tables** (`expected_schema/0`, `PhoenixKitBilling.ExpectedSchema`), so `mix phoenix_kit.repair` and `mix phoenix_kit.doctor` check and repair them again, now from the module's own chain instead of core's manifest. Generated from `PhoenixKitBilling.Migrations` by core's `dev_docs/squash/generate_module_manifest.exs`, never edited by hand. Core uses it from the first release after 2.64.1; before that nothing reads it. Repair is additive (it creates what is missing and reports the rest) and checks the tables only while the database is at the chain's current version. No migration.

### Changed

- **Core pin widened to `>= 2.65.0 and < 4.0.0`:** works with core 3.x (core 3.0 stops creating the module tables; this module's own chain builds its tables). The floor is the first core with the `file_references/0` and `expected_schema/0` callbacks, which now carry `@impl PhoenixKit.Module`.

- The migration chain is now V6. V2 and V3 alter `phoenix_kit_currencies` and
  `phoenix_kit_orders`, which V4 creates, so on a database without core's copy
  of those tables the chain failed at V2 before adopting anything. V6 emits the
  base `CREATE TABLE IF NOT EXISTS` of those two tables between V1 and V2 (a
  no-op wherever core created them), carrying core's seed rows (the EUR/GBP/USD
  currencies and the bank transfer, cash on delivery, PayPal and card payment
  options) only when it creates the table itself, never over a host's own rows.
  Published versions' statements are untouched, and `down/1` never drops a
  table. With it the chain builds all eleven tables without core
  (`test/phoenix_kit_billing/integration/migrations_build_alone_test.exs`, core's
  `ModuleChainCheck`). See core's
  `dev_docs/plans/2026-10-25-module-table-ownership.md`.

### Fixed

- Four subscription tests no longer `@tag :skip`: `subscription_type_uuid`
  exists on a from-scratch build, so the documented "core chain gap" is gone.
  The matching AGENTS.md landmine and TODO are removed.

## 0.23.0 - 2026-10-24

An order revision and sync mark for external systems (PR #54), locked order
transitions and refund bounds (PR #56), an `:order_refunded` event (PR #57)
and working payment confirmation links (PR #58).

### Added

- **Order revision and external sync mark.** `PhoenixKitBilling.Order.revision/1`
  counts the changes an external system cares about (status, amounts, order
  number, buyer, the confirmation/payment/cancellation times), bumped under the
  order row lock. `PhoenixKitBilling.put_order_sync/2` records an external
  system's mark (`state: "synced" | "failed"`, the `revision` it took, and
  optional `external_id`, `external_number`, `external_status`, `error`) in
  `metadata["sync"]` without touching the order or broadcasting; it returns
  `{:error, :stale_revision}` when the order changed since that revision, and
  refuses a mark with no revision. `Order.sync/1` reports the mark, or
  `"pending"` once the order changes again, and `Order.where_sync/2`
  narrows a query to `:pending`, `:synced` or `:any` orders. (PR #54)
- **`:order_refunded` event** on `phoenix_kit:billing:orders` and the per-user
  orders topic (`Events.broadcast_order_refunded/1`), sent when an order is
  marked refunded, including by the refund that zeroes its invoice. The admin
  order list and detail pages refresh on it. (PR #57)

### Changed

- `confirm_order/1`, `mark_order_paid/2`, `mark_order_refunded/1` and
  `cancel_order/2` lock the order row and check the transition against the
  stored status, so a payment and a cancellation racing on the same order can
  no longer both succeed. Refusals are returned, not raised. The lock is
  `FOR NO KEY UPDATE`, so it does not block an invoice being created for the
  order. (PR #56)
- A refund larger than the invoice's locked `paid_amount` returns
  `{:error, :exceeds_paid_amount}` instead of raising
  `Ecto.InvalidChangesetError`. (PR #56)
- Order events raised by a payment or refund (`:order_confirmed`,
  `:order_paid`, `:order_refunded`) are broadcast after the transaction
  commits, alongside the invoice and transaction events, so a listener that
  re-reads the order sees the new state and a rolled-back payment announces
  nothing. The standalone order functions still broadcast as before.
- The Gettext backend compiles one module per locale and domain, so the
  catalogues compile in parallel instead of holding up dependent apps.
  Lookups are unchanged. (PR #53)
- Dependencies refreshed to `phoenix_kit` 2.64.1. The `phoenix_kit`
  requirement is unchanged.

### Fixed

- **"Print Payment Confirmation" on the invoice page and "View payment
  confirmation online" in the email led to a 404**; both now link to the
  `payment-confirmation` route. (PR #58)
- The payment confirmation and credit note print pages refuse a transaction
  that belongs to another invoice (it used to print one invoice's customer
  next to another's payment), report "Transaction is not a payment" / "is not
  a refund" instead of claiming billing is disabled, and re-validate when
  navigated to another invoice.
- A refund applied to an invoice whose `paid_amount` the caller held stale
  could leave the column out of step with the ledger; it is now applied to the
  locked invoice.

## 0.22.0 - 2026-10-13

The avatar dropdown lists "My Orders" and "Billing Profiles" beside a shop
(PR #52).

### Added

- **Avatar-menu entries for the user tabs.** Both user-dashboard tabs carry the
  core `user_menu:` option, gated by `PhoenixKitBilling.user_menu_with_shop?/1`:
  they appear in the dropdown only while the shop module (key `"shop"`,
  duck-typed) is installed and enabled. A core without the option ignores it, so
  the dependency floor is unchanged.

### Tests

- The shop gate is now covered on its positive path too: a stand-in `"shop"`
  module registered in `ModuleRegistry` proves the tabs reach the dropdown while
  it is enabled and leave it when it is switched off.

## 0.21.0 - 2026-10-10

A shared billing profile form (PR #50), the dashboard edit-link fix (PR #49)
and Ukrainian printed documents (PR #51).

### Added

- **`Web.Components.BillingProfileFields`** — the billing profile form fields,
  defined once and rendered by the dashboard form, the admin form and any other
  caller (the e-commerce checkout). Inputs bind to `@form[:field]`; the caller
  owns the `<form>`, its events and the submit button.
- `BillingProfile.fields_changeset/3` and `BillingProfile.form_fields/0` — the
  user-facing field rules without the owner or `is_default`, with
  `:require_email` and `:require_address` options, so a form with no persisted
  owner yet can validate. Field lengths mirror the column sizes and count code
  points like Postgres.
- **German (`de`) and French (`fr`) catalogues** for the shared billing profile
  form; every other string falls back to English.
- Ukrainian translations for the printed billing documents and the billing
  profile form.

### Changed

- The billing profile validation messages are translated through
  `PhoenixKitBilling.Gettext`.
- The business billing profile label drops its "EU" qualifier.
- `get_default_billing_profile/1` returns the most recently updated default
  instead of raising when older data holds several.

### Fixed

- **The dashboard "Edit billing profile" link opened the "New Billing Profile"
  form**, and saving created a duplicate. Core routes the page with `:uuid`; the
  form read only `id`. Both are accepted now.
- Saving a billing profile as default clears the flag on the user's other
  profiles in the same transaction, so a user keeps one default.
- An over-long display name (first + last name) is cut to the column size
  instead of raising `Postgrex.Error`.

## 0.20.0 - 2026-10-10

Ukrainian translations (PR #47) and translated, branded printable documents
(PR #48).

### Added

- **Ukrainian (`uk`)** — a complete `priv/gettext/uk` catalogue (675 entries,
  plurals included); the four financial emails render in Ukrainian.
- **Printed-document branding.** A "Printed Documents" card under Billing →
  Settings sets a logo (a media-library file; unset falls back to the project
  logo, then the company name) and a footer text of up to 1000 characters.
  Both close every printable document, and the footer closes every financial
  email too. A PNG/JPEG/GIF billing logo replaces the site logo in the email
  header. Saving needs `manage_settings`. New settings:
  `billing_document_logo_file_uuid`, `billing_document_footer`.
- `PhoenixKitBilling.DocumentBranding` and `Web.Components.PrintDocument`
  (the shared parts of the four print views).

### Changed

- **The invoice, receipt, credit note and payment confirmation print views are
  translated** (`en`, `et`, `ru`, `uk`): labels, dates (with genitive month
  names) and `<html lang>` follow the locale. The company address is written
  in the reader's language, postal-code-first for UA/RU/BY/KZ, and the same
  formatting now applies to the customer.
- The seller block shows the registration number; the invoice's bank block
  shows the account holder and drops empty rows.

### Fixed

- **The invoice's parties were swapped** — the seller now sits under From and
  the customer under Bill To.
- The invoice status filter's "Voided" option no longer reads as the action
  label "Void" in Ukrainian.

## 0.19.1 - 2026-10-04

Follow-up fixes to the 0.19.0 billing emails (PR #46 review).

### Fixed

- **Billing's email copy could come out in the sender's language.** The
  defaults relied on core to install the customer's locale for billing's own
  Gettext backend, which core before 2.48.0 does not do and later cores do not
  do over a locale already set on that backend. `email_send_opts/4` now
  resolves the customer's (or the site's) language itself and builds the
  defaults inside it, restoring the caller's locale afterwards.
- **Dates in the emails were English in every locale.** Invoice, due, payment
  and refund dates are now written in the customer's language
  (`Oct 16, 2026`, `16 Okt 2026`, `16 Окт 2026`).
- **The plain-text bodies kept empty sections.** Bank-transfer details, VAT
  lines and links to the document are now left out of the plain text as well as
  the HTML when the send has no value for them; a bank name or SWIFT code is
  optional on its own, and the payment confirmation's text footer carries VAT
  like its HTML footer.
- A missing due date no longer prints "Please pay it by -."

### Changed

- Gettext: the plain-text email bodies are translated by section (`en`, `et`,
  `ru` updated).

## 0.19.0 - 2026-10-04

Billing emails rebuilt on core's Markdown email parts, with a line-items table,
the `billing` layout group and the customer's own language (PR #46).

### Changed

- **⚠️ Requires `phoenix_kit >= 2.44.0 and < 3.0.0`** (was `>= 2.38.0`).
  The email defaults are a `markdown` part sent in the `billing` layout group,
  and the emails register with core's preview through `email_templates/0` — all
  first shipped in core 2.44.0. Hosts on core 2.38–2.43 stay on 0.18.x.
- **The four financial emails** (invoice, receipt, credit note, payment
  confirmation) are now a `subject`, a `markdown` body and a separate `text`
  body. The HTML version has a button to the document, the line items as a
  styled table, and the company's details as a closing block. The button, the
  invoice's bank-transfer section and each blank company line are left out when
  the send has no value for them. A database template still wins over all of
  it, so an install that customized one keeps its copy.
- **Line items are HTML-escaped.** `line_items_html` (the bare `<tr>` rows for
  database templates) used to interpolate item names and descriptions raw.
- The emails are sent in the customer's own `preferred_locale` rather than the
  site's default language (billing's own copy follows it on core 2.48.0 and up).

### Added

- `PhoenixKitBilling.email_send_opts/4` — everything a financial email's send
  passes: the defaults, `layout: "billing"` and the customer's `locale:`.
- `PhoenixKitBilling.email_templates/0` (and the compat delegate): the four
  emails, with sample values, in core's email preview at
  `/admin/settings/email-sending/preview`.
- `EmailDefaults.line_items_table_html/2` and the `{{{line_items_table_html}}}`
  variable, plus `company_vat` on the payment-confirmation email.
- A host can restyle billing emails with `_layout-billing`, `_header-billing`
  and `_footer-billing` files.

## 0.18.0 - 2026-09-28

Actor and activity logging through core, and a full header trail on every
billing admin page (PR #44); spec references written in English (PR #45).

### Changed

- **⚠️ Requires `phoenix_kit >= 2.38.0 and < 3.0.0`** (was `~> 2.26`).
  Activity logging now reads the actor and role through
  `PhoenixKitWeb.Actor` and writes through `PhoenixKit.Activity.log/3`, both
  first shipped in core 2.38.0 and called without a feature check, so an
  older core cannot compile this release. Hosts on core 2.26–2.37 stay on
  0.17.x.
- **Admin header trail.** Every billing page now sets core's
  `page_section`, `page_crumbs` and `page_title`, so the header reads
  `Admin Panel / Billing / Orders / ORD-…` with links back up instead of
  `Admin Panel / <title>`. Titles no longer carry a dash-joined trail
  ("Order %{number}", "Edit Order %{number}"); edit pages are titled "Edit"
  and the form's own heading names the page. Settings pages sit under
  "Settings".
- Gettext: new msgids "New order", "New subscription", "New subscription
  type", "New billing profile" and "Providers" (translated in `et` and
  `ru`); four unused msgids dropped.
- Code comments and test names write the per-domain-currency spec's stage
  labels in English (`E1`–`E5`, `item N`). No behaviour change.

## 0.17.0 - 2026-09-21

Guest payers, a durable invoice-event hook for other modules, and EveryPay
payments that record (PR #43).

### Added

- **`PhoenixKitBilling.InvoiceEvents`** — a durable way for other modules to
  learn that an invoice was paid, refunded or voided. A PhoenixKit module
  exports `billing_invoice_event_handlers/0` (or a host sets
  `config :phoenix_kit_billing, invoice_event_handlers: [...]`); each handler
  implements `handle_invoice_event/2`. Events are enqueued as one
  `InvoiceEventWorker` Oban job per handler (queue `:billing`) in the same
  transaction as the invoice change, delivered at least once with the invoice
  as it is at delivery. `:refunded` fires for partial and full refunds alike.
- **Guest payers (migration V5).** An invoice's payer is either a user or a
  billing email: `phoenix_kit_invoices.user_uuid` and
  `phoenix_kit_transactions.user_uuid` become nullable, guarded by the
  `phoenix_kit_invoices_payer_check` CHECK and the changeset. Invoice, receipt,
  credit-note and payment-confirmation emails go to the billing email; the
  admin list, detail and print views show it. Rolling back below V5 refuses
  while guest rows exist. Run `mix phoenix_kit.update` to apply.
- `Invoice.payer_email/1` and `Invoice.payer_name/1`.

### Fixed

- EveryPay payments failed to record (`"everypay"` was missing from the
  transaction payment-method whitelist): the customer was charged and the
  invoice stayed unpaid. EveryPay now also displays as "EveryPay".
- A provider-confirmed payment that settles an invoice now broadcasts
  `{:invoice_paid, _}` (only the admin *Mark paid* action did), and
  `record_payment/3` broadcasts after commit instead of inside the transaction.

## 0.16.0 - 2026-09-16

Free-typed decimal form fields via core's `<.decimal_input>` (PR #42).

### Changed

- **Requires `phoenix_kit ~> 2.26`** (was `~> 2.0`). `<.decimal_input>` and
  `PhoenixKit.Utils.Number.parse_decimal/2` first shipped in core 2.26.0 and the
  component is imported at compile time, so an older core cannot compile this
  release. Hosts on core 2.0–2.25 must upgrade core first.
- Tax rate (settings), exchange rate (currencies), subscription type price,
  invoice payment and refund amounts, and order line-item unit price now use
  `<.decimal_input>`: a comma or a dot both work, nothing is rounded, and the
  browser no longer blocks a submit over `step`/locale mismatches.
- `record_payment/3`, `record_refund/3` and the order form parse amounts with
  `Number.parse_decimal/2`, so `"12,50"` is 12.50 instead of 12.

### Fixed

- A default tax rate outside 0–100 is rejected with a flash instead of saved
  (the browser's `min`/`max` guard went away with `type="number"`), and the rest
  of the submitted settings form stays as typed.
- A garbage subscription type price shows "is invalid" instead of crashing the
  LiveView (`Decimal.new/1` raised).
- The subscription type form's Name, Slug and Price labels showed two required
  asterisks.

## 0.15.1 - 2026-09-09

Fail-closed PayPal webhook signature verification (PR #41).

### Fixed

- **Security:** `PhoenixKitBilling.Providers.PayPal.verify_webhook_signature/3`
  no longer accepts a PayPal webhook unconditionally when the signature
  argument isn't a headers map. The webhook controller always passes the
  signature as a plain string (same as Stripe/Razorpay), so this catch-all
  was the only path ever exercised in production and used to return `:ok`
  unconditionally — any forged request, signed or not, was accepted and
  processed as a genuine payment event. It now returns
  `{:error, :invalid_signature}` (fail-closed), and the webhook controller
  responds `401`. Full PayPal signature verification (collecting PayPal's
  five `paypal-transmission-*`/`paypal-cert-url` headers into a map) is
  separate, larger work, not included here — until it ships, the PayPal
  webhook endpoint rejects all requests, including genuine ones, which is
  the correct trade-off for a payments webhook.

## 0.15.0 - 2026-09-09

Migration chain hardening plus V4 adoption of the ten remaining
core-baseline tables (PR #39).

### Added

- **V4** adopts `phoenix_kit_billing_profiles`, `phoenix_kit_currencies`,
  `phoenix_kit_invoices`, `phoenix_kit_orders`, `phoenix_kit_transactions`,
  `phoenix_kit_payment_methods`, `phoenix_kit_subscriptions`,
  `phoenix_kit_webhook_events`, `phoenix_kit_payment_options` and
  `phoenix_kit_subscription_types` under core's exact object names — the
  same pure-adoption contract V1 already established for
  `phoenix_kit_payment_provider_configs`. A no-op on any host where core
  already created these tables; creates them on a future baseline that
  doesn't. `current_version/0` is now `4`.

### Fixed

- `up_statements/2`/`down_statements/2` reject an out-of-range `:version`
  target instead of silently clamping it — a hand-written call passing a
  too-high target used to stamp a `pkb_schema:` marker the chain doesn't
  have, permanently hiding every later real version.
- `up/1`/`down/1` now read `:version` from a map `opts` as well as a
  keyword list; a map-shaped call used to silently default to the latest
  (or oldest) version instead of the one requested.
- `up_statements(prefix, 0)` no longer raises `FunctionClauseError` —
  "apply up to version 0" is now a defined no-op.
- The schema-prefix fallback validator (used when core's own
  `validate_prefix!/1` isn't loaded) now matches core's rule byte-for-byte
  (lower-case only, 20-byte cap) instead of a looser, uppercase-permitting,
  unbounded regex.

## 0.14.0 - 2026-09-08

Per-domain currency, stage E5: exchange-rate provider hook and provider
minor units (PR #38, #40).

### Added

- **`PhoenixKitBilling.refresh_rates_from_provider/1`** — an optional
  `:fx_rate_provider` hook (`config :phoenix_kit, :fx_rate_provider, {mod,
  fun}`) for a host that wants to pull exchange rates from an external
  feed. Rates otherwise stay manual, as before. Validates every entry
  before any write and refuses the whole batch on a single bad one
  (unknown currency, non-numeric, non-positive, or more/less precision
  than `phoenix_kit_currencies.exchange_rate`'s `numeric(15,6)` column can
  hold), skips the base currency, and runs inside one transaction with the
  base currency row locked so it cannot straddle a concurrent
  `set_default_currency/1` or `change_base_currency/2`. Ships with `mix
  phoenix_kit_billing.refresh_fx_rates` (dry-run by default, `--apply` to
  write) as the intended trigger — nothing schedules it automatically.
- **`PhoenixKitBilling.Providers.MinorUnits`** — converts between a
  shop-side `Decimal` amount and a payment provider's integer minor unit
  using the currency's own `decimal_places`, the single place this
  conversion now happens.

### Fixed

- **Every payment provider (Stripe, PayPal, Razorpay, EveryPay) converted
  amounts using a hard-coded ×100 factor**, correct only for two-decimal
  currencies. A zero-decimal currency (JPY, KRW) was charged **100×** its
  intended amount; a three-decimal one (BHD, KWD) was silently truncated.
  All four providers' outbound (checkout/charge/refund) and inbound
  (webhook confirmation) amount conversions now go through `MinorUnits`,
  keyed off each currency's actual `decimal_places`.
- **`Transaction.currency` no longer silently defaults to `"EUR"`.** A
  caller that omits it now gets a validation error instead of a
  transaction honestly mislabeled with the wrong currency.

## 0.13.0 - 2026-09-07

Per-domain currency, stages E2 and E3 (PR #33, #34).

### Added

- **`rounding_rule` is now applied by `Currency.present/3`.** Four rules —
  `"exact"` (default), `"charm_99"` (round down to X.99), `"charm_90"`
  (nearest X.90), `"integer"` (whole units) — applied once to the raw
  converted amount, identically on the live and frozen (order/cart snapshot)
  paths, never to the base currency. A charm rule requires a currency with
  exactly two decimal places; the changeset now rejects the combination.
- **`{:currencies_changed, code}` PubSub event** (`Events.subscribe_currencies/0`)
  — broadcast by every currency writer (create/update/set_default/delete/
  change_base_currency) after its cache invalidation is guaranteed applied,
  so a storefront tab can re-render converted prices live instead of on
  reload.
- **`PhoenixKitBilling.change_base_currency/2`** — switches the shop's base
  currency: renormalizes every rate against the new base and promotes it to
  `1.0`, inside one transaction with a caller-supplied `opts[:reprice]`
  callback (for recomputing catalog/shipping prices, which this package does
  not own) run strictly between those two steps. Requires an explicit
  `opts[:catalog_size]` so a non-empty catalog can't be silently re-priced
  by omission.
- **Exchange-rate age tracking.** `rate_updated_at` is now stamped by every
  currency write that actually changes the rate. `Currency.stale?/2` and
  `PhoenixKitBilling.currencies_with_stale_rates/0` flag rates older than
  the `fx_rate_max_age_days` setting (default 30 days) — a stale rate still
  converts, it only surfaces a one-time-per-process log warning and an
  admin banner/badge on the Currencies page.

## 0.12.0 - 2026-09-07

Phase B of retiring the `phoenix_kit_email_templates` table. Plan:
`phoenix_kit/dev_docs/plans/2026-09-06-templates-table-split.md`.

### Added

- **`PhoenixKitBilling.EmailDefaults` — this package now owns the content of
  its own four emails.** Invoice, receipt, credit note and payment
  confirmation were seeded rows in a table belonging to `phoenix_kit_emails`,
  which is why that package hardcoded billing's copy. That table is being
  retired; without this, all four emails would stop sending when it goes.

  The content is passed to core as `:defaults` (a zero-arity function, so core
  evaluates it inside the *recipient's* locale rather than whatever locale a
  background job happens to be in). Resolution order is unchanged: an active
  database template, then a host override file, then this.

  **Nothing changes for an existing install.** A host that customized one of
  these templates keeps its customization, because the database row still
  wins. Requires core ≥ 2.17 to take effect; older cores ignore the option, so
  the pin stays at `~> 2.0`.

- Subjects and bodies are now translated into `et` and `ru`. They were
  English-only for every recipient before, because the seeded rows carried a
  single `"en"` value.

### Fixed

- Ten `et`/`ru` strings were serving a translation matched from a *different*
  msgid — "Manage invoices" read as *manage currencies*, and "Subscription
  extended by %{days} days" had dropped the placeholder and hardcoded 30 days.
  Rewritten by hand.

### Known gap

- **The four emails no longer carry an HTML body once the templates table is
  dropped**, only plain text. The shipped HTML was roughly 200 lines each of
  inline markup with the header and footer copy-pasted between them — the
  duplication the shared layout layer exists to remove — and re-homing it here
  would bake that into a second package immediately before deleting it. The
  layout layer has to land before the table is dropped. Until then nothing
  changes, because the database row still wins.

## 0.11.0 - 2026-09-06

PR #31, PR #32, plus the post-merge review of #32. Full findings in
`dev_docs/pull_requests/2026/31-set-default-currency-repromote/CLAUDE_REVIEW.md`
and `dev_docs/pull_requests/2026/32-currency-e1-display-currency-cache/CLAUDE_REVIEW.md`.

### Added

- **Request-scoped display currency.** `Currency.put_request_currency/1` /
  `get_request_currency/0` let a host set, per request, the currency a
  shopper should see and be charged in, independent of the shop's base
  currency. `get_base_currency/0` (cached), `get_display_currency/0` and
  `resolve_display_currency/1` resolve it with a fail-safe: an unknown,
  disabled, or non-positive-rate code falls back to the base currency and
  logs once per process per offending code, rather than crashing or showing
  a broken price.
- **`Currency.present/3`** — the one place a base-currency amount becomes a
  display-currency amount. Resolves the base and target fresh on every call
  (a rate edit is visible on the next call), or, with `opts[:rate]`, uses a
  caller's own frozen rate (a cart's or order's snapshot) without
  re-checking the target's live usability — a frozen rate must survive the
  target being disabled after the freeze.
- **`Currency.effective_rate/2`** — the `base -> target` multiplier a cart
  freezes at creation, rounded to six decimal places.
- **Currency-table caching (§13).** `get_base_currency/0` and
  `get_currency_by_code/1` are backed by a `PhoenixKit.Cache` instance
  (5 minute TTL), invalidated wholesale by every currency writer. Cuts
  `Currency.present/3`'s per-call query cost from 3 to ~0 once warm — a
  catalog page converting dozens of prices no longer pays for it per price.
- **Migration chain V3** — adds `phoenix_kit_orders.base_currency`,
  `.exchange_rate` and `.base_total` (nullable, no backfill), the columns
  `PhoenixKitBilling.Order` now declares for a later stage's frozen order
  pricing. Added post-merge: PR #32 shipped the schema fields on the
  assumption that a core release would add these columns, but the core
  release in question had not been published, so every `Order` query broke
  on the currently published core. This chain now adds them itself, using
  the same names/types that core release will use, so its own
  `ADD COLUMN IF NOT EXISTS` and backfill still work unchanged once it ships.

### Changed

- **`billing_default_currency` is no longer read.** Every internal reader
  (order/subscription creation, dashboard stats, the order form) now uses
  the `is_default` row of `phoenix_kit_currencies` via `get_base_currency/0`.
  The dead "Default Currency" select on the settings page (it wrote a
  setting nothing read) is removed along with it.

### Fixed

- **`set_default_currency/1`: re-promoting the currency that is already
  default no longer clears `is_default` entirely.** The base-rate
  renormalization added in 0.10.0 demoted the target's own row in the
  database while the caller's in-memory struct still read `is_default:
  true`, so Ecto's changeset diff saw no change and never re-promoted it.
  The function now reloads the row before both the guard check and the
  promoting changeset, and forces `:is_default`/`:exchange_rate` into the
  changeset regardless of what the reload reports.

## 0.10.0 - 2026-09-05

PR #30, plus the post-merge review. Full findings in
`dev_docs/pull_requests/2026/30-currency-hygiene-e0/CLAUDE_REVIEW.md`.

### Added

- **Migration chain V2** — a partial unique index
  `phoenix_kit_currencies_default_uidx ON (is_default) WHERE is_default`, so
  two default currencies can no longer coexist and crash
  `get_default_currency/0`; plus `rounding_rule` and `rate_updated_at`
  columns on `phoenix_kit_currencies` (no readers yet — `"exact"` reproduces
  today's rounding). `up/1` now honours a `:version` target, and `down/1`
  below V2 drops the index and both columns — never the core-created table.
  V2 demotes surplus default rows immediately before creating the index, so
  the migration also repairs a database that is already in the state the
  index forbids.

### Changed

- **The base currency's rate is now an enforced invariant.**
  `set_default_currency/1` renormalizes every `exchange_rate` against the
  incoming base before promoting it at exactly `1.0`. Ratios are preserved,
  so no converted amount moves — only the displayed numbers become honest.
  A nil or non-positive base rate is refused with `{:error, :invalid_base_rate}`.
  The admin currency list always shows the numeric rate and warns when the
  base row's rate is not 1.0.
- **Payment providers require an explicit `:currency`.** The hardcoded
  fallbacks are gone from Stripe, PayPal and Razorpay: a caller that omits
  the currency raises instead of silently charging in euros (or, on
  Razorpay, rupees). EveryPay is exempt — it charges in the currency fixed
  by the processing account. A full refund still needs no currency. The
  `Provider` behaviour documents which calls raise.
- **`Order.currency` and `Invoice.currency` lost their `"EUR"` schema
  default**, so a missing currency is a loud changeset error rather than a
  silent euro. `Transaction.currency` keeps its default until it gets the
  same validation.

### Fixed

- **`Currency.changeset/2` declares the new default-currency constraint**, so
  a second `is_default` row returns `{:error, changeset}` instead of raising
  `Ecto.ConstraintError` out of `create_currency/1` / `update_currency/2`.
- **The test harness applies this module's migration chain.** From V2 on the
  `Currency` schema declares columns only the chain creates; without it every
  DB-backed currency test raised `undefined_column`.

## 0.9.0 - 2026-08-26

PR #29, plus the post-merge review. Full findings in
`dev_docs/pull_requests/2026/29-migration-module-payment-provider-configs/CLAUDE_REVIEW.md`.

### Added

- **`migration_module/0`**, declaring `PhoenixKitBilling.Migrations` — this
  package's first module-owned versioned migration chain, discovered by
  core's `mix phoenix_kit.update`.
- **Adopts `phoenix_kit_payment_provider_configs`.** The table is
  core-created (V135 baseline); this chain's V1 stamps a `pkb_schema:1`
  marker without changing its shape, taking ownership of the table's future
  evolution. No application code reads or writes the table yet — provider
  credentials still live in `phoenix_kit_settings`.

## 0.8.1 - 2026-08-21

### Changed

- **The four billing-settings tab strips are one `<.settings_tabs>`
  component**, rendered through core's `<.nav_tabs>`. daisyUI 4's
  `tabs-boxed` is gone with them. Tabs use `:path` so the strip still
  works against every 2.x core (#26).

### Fixed

- Dropped a duplicate `alias PhoenixKit.Utils.Routes` in
  `provider_settings.ex` that the new import landed between (post-merge).

## 0.8.0 - 2026-08-18

PR #23 (customer-facing "My Orders" screen) and PR #24 (email-fallback
visibility, round 2), plus the post-merge review of both. Full findings in
`dev_docs/pull_requests/2026/23-customer-orders-dashboard/CLAUDE_REVIEW.md`
and `dev_docs/pull_requests/2026/24-fix-email-fallback-visibility/CLAUDE_REVIEW.md`.

### Added

- **Customer-facing "My Orders" dashboard.** `:dashboard_orders` previously
  registered a tab with no `:live_view`, so the tab→route mechanism
  silently produced no route and every customer link to it 404'd. Adds
  `PhoenixKitBilling.Web.UserOrders`: a read-only list of the current
  user's own orders, each with its invoices and each invoice's
  payment/refund transactions. Wired up at `/dashboard/billing-orders` —
  not `/dashboard/orders`, which core hardcodes for `phoenix_kit_ecommerce`'s
  own orders screen and would collide with on a host running both modules
  (#23).
- `list_user_orders/3` gained an opt-in `:preload` option (default `[]`,
  so no existing caller's query shape changes) (#23).

### Fixed

- **⚠️ Breaking:** `send_invoice/2`, `send_receipt/2`, `send_credit_note/3`,
  and `send_payment_confirmation/3` used to discard whether the customer
  was actually emailed and unconditionally return `{:ok, record}`. On an
  install with `phoenix_kit_emails` not installed — a supported, ongoing
  configuration, not a transient error — every send after the first one
  in a boot looked exactly like a real email going out: no return-value
  signal, and the one log line for it had already fired and deduplicated.
  All four now return `{:ok, record, email_result}` — `:skipped` when
  `:send_email` is `false`, otherwise the underlying send result,
  including `{:error, :emails_module_not_installed}` when that's what
  happened. Callers that only care whether the billing operation itself
  succeeded can keep matching `{:ok, record, _}`; callers that care
  whether the customer was actually emailed check the third element. The
  4 admin "send" actions in `InvoiceDetail` now flash an accurate warning
  instead of always claiming success, and the webhook processor logs a
  receipt's email failure distinctly without failing the webhook (#24).
- `send_email_if_available/4` checked `Code.ensure_loaded?(PhoenixKit.Modules.Emails)`
  — the sibling package's namespace module — then called a function on
  `Templates`, a different module one level down that can be absent even
  when the namespace module is loaded (a partial/stale
  `phoenix_kit_emails` install). Now checks `Templates` itself directly
  (#24).
- The 8 `get_dashboard_stats/0` query helpers rescued a real query failure
  (bad connection, a mid-flight migration, a locked table) straight to
  `0` / `Decimal.new(0)` with no log line — indistinguishable on the
  admin dashboard from an actually-empty, healthy system. Now logged as a
  warning before falling back; the fallback values themselves are
  unchanged (#24).
- `Activity.log/2` silently rescued `Postgrex.Error` and
  `DBConnection.OwnershipError` to bare `:ok`. Verified unreachable in
  practice (core's own `PhoenixKit.Activity.log/1` already rescues
  internally and returns `{:error, _}`), but collapsed into the same
  logged-and-returned `{:error, _}` path as every other failure rather
  than relying on an undocumented core internal to keep making it dead
  code (#24).
- Fixed a `mix test` break on `main` left by these two PRs merging in
  parallel: `user_orders_test.exs` (#23) was written against the old
  2-tuple `send_invoice/2` return shape and never saw #24's contract
  change, and its new-file `mix credo --strict` violations were blocking
  `mix precommit`. No production code affected.

## 0.7.4 - 2026-08-17

### Fixed

- Billing print views (`InvoicePrint`, `ReceiptPrint`, `CreditNotePrint`,
  `PaymentConfirmationPrint`) and `InvoiceDetail.Actions.reload_invoice/1`
  never preloaded `:user`, but their templates read
  `@invoice.user.email` — `KeyError: key :email not found in:
  #Ecto.Association.NotLoaded<...>` on every visit. All 8 public
  `send_*_email/2,3` functions in `PhoenixKitBilling` had the same gap in
  their own `ensure_preloaded/2` call. Fixed by adding `:user` to every
  preload list that feeds one of these reads (#22).
- `CreditNotePrint` and `PaymentConfirmationPrint` never mounted: their
  `do_mount` pattern-matched on `"id"`, but the registered route binds
  `:invoice_uuid` (#22).
- `Paths.payment_confirmation/2` built `.../invoices/:id/payment/:txn_uuid`
  instead of the registered `.../payment-confirmation/:txn_uuid` — same bug
  class as the route-param fix above, in the one file PR #22 didn't touch.
  Currently unreferenced by any call site, so it never 404'd in practice.

## 0.7.3 - 2026-08-17

### Fixed

- `PhoenixKitBilling.CoreCompat`'s moduledoc and
  `core_api_contract_test.exs`'s moduledoc claimed `mix.exs` admits
  `phoenix_kit` 1.7.214 up to 3.0.0 — stale, left over from a branch commit
  (PR #21) that was superseded when the branch merged upstream's `~> 2.0`
  pin. The actual requirement (`~> 2.0`, core 1.7 excluded) was already
  correct in `mix.exs`, `AGENTS.md`, and `core_pin_conformance_test.exs`;
  only these two docstrings disagreed with it. No behaviour change.

## 0.7.2 - 2026-08-13

### i18n

- The example placeholders in both billing profile forms now go through
  Gettext. Every label around them already did, so an Estonian or Russian
  user saw fully translated labels with English examples underneath —
  `John`, `Doe`, `Tallinn`, `Harju`, `Acme Corp OÜ`. Added to the `et`, `ru`
  and `en` catalogues. Format-only placeholders (`john@example.com`,
  `+372 5555 5555`, `EE123456789`, `10115`) are deliberately left literal —
  they read the same in every locale (#20).

### Changed

- Dependency updates: `phoenix_kit` 2.3.0.

## 0.7.1 - 2026-08-11

### Changed

- Dependency updates: `phoenix_kit` 2.2.0 and the transitive set it pulls
  (`phoenix` 1.8.10, `hackney` 4.7.3). No source changes in this package.

## [0.7.0] - 2026-08-10

### Changed

- **⚠️ Requires `phoenix_kit ~> 2.0`.** The core pin moved from `~> 1.7.214` to
  `~> 2.0`, so this release no longer resolves against core 1.7.

  Core 2.0.0 squashes the migration chain into a single `V135` baseline and makes
  V135 the chain's floor: `mix ecto.migrate` now *refuses* on a database below it
  rather than migrating. Check `mix phoenix_kit.status` **before** upgrading. A
  host below V135 must install `phoenix_kit 1.7.236` — the migration bridge, the
  last release carrying the full pre-squash chain — migrate until the reported
  version is at least V135, and only then move to 2.0.

  This package does not call migration internals, so the change is the pin
  itself; there is no behaviour change in billing.

## [0.6.0] - 2026-08-09

PR #18 plus its post-merge review. The PR contributes a **Customer billing** tab
to the `phoenix_kit_projects` hub. The review found the tab's unlinked state
enumerating every billing profile in the installation, and four places where it
reimplemented shared billing UI or skipped conventions the sibling CRM tab
already follows. Full findings in
`dev_docs/pull_requests/2026/18-project-billing-tab/CLAUDE_REVIEW.md`.

### Added
- **`phoenix_kit_project_extensions/0` — the Customer billing tab for the projects hub** (PR #18). A duck-typed catalog entry (plain maps; no dependency on `phoenix_kit_projects`, no FK) that links a project to a billing profile by UUID and renders that customer's recent invoices inside the project page via `PhoenixKitBilling.Web.ProjectBillingLive`. Honestly labeled: the tab is the linked **customer's** money — everything on their profile, across everything they buy — not a per-project P&L. `rate_cents_per_hour` lives on the same extension so the projects-side ledger→invoice bridge and this tab share one money-settings home. `default_enabled: false`.
- **`:limit` filter for the invoice list functions.** `list_invoices/1` and `list_user_invoices/2` now accept `%{limit: n}`, so rollup panels can ask for the most recent few instead of loading a customer's entire invoice history and slicing it in memory.

### Fixed
- **The unlinked Customer billing tab disclosed every billing profile in the installation.** With no profile linked, the tab called `list_billing_profiles/1` with no options — which applies no user, type, search or pagination filter — and rendered every row's display name *and* UUID. Any project member opening the tab saw the identity of every customer of the whole host app, including people with no relationship to that project, and a host with thousands of profiles rendered all of them into the page on every mount. The empty state now links out to Billing › Profiles, matching the sibling CRM tab.
- **Voided and draft invoices rendered the wrong color in the tab.** It defined its own status→badge clauses instead of using `Web.Components.InvoiceStatusBadge`, and two of the five statuses disagreed with the shared component: `void` came out neutral-gray instead of red, and `draft` came out warning-yellow instead of gray. Now uses the shared component, so the two lists cannot drift again.
- **Money in the tab bypassed `Web.Components.CurrencyDisplay`**, rendering `1234.50 EUR` where the rest of billing renders `€1,234.50` — no symbol, no thousand separators, and a hardcoded 2-decimal round that is wrong for the zero-decimal currencies the shared component already handles (JPY, HUF).
- **The tab ignored the hub's locale and used no gettext.** The projects hub passes `"locale"` in the embed session; the tab dropped it and hardcoded English, so the pane rendered untranslated inside otherwise-translated ru/et project pages. All strings are now gettext-backed with `en`/`ru`/`et` translations; the catalogues are back to zero untranslated and zero fuzzy entries.

### Changed
- **The tab's reads moved behind a `connected?/1` guard.** They ran in `mount/3`, which executes twice on a full page load, so every query was paid for twice and the first result discarded. The hub requires contributed tab LVs to be mountable off-router with no `handle_params/3` (it renders them via `live_render`), which rules out the usual `handle_params` split — a new regression test asserts the LV does not export `handle_params/3`, since that failure is otherwise only visible from the projects side.
- The invoice table now fetches one row over its display cap and says "Showing the 15 most recent invoices." when there are more, instead of silently truncating.

## [0.5.3] - 2026-08-06

PR #17 plus its post-merge review. The PR fixed a callback whose absence is
completely silent; the review found the same callback still missing on the
module's other public face, and a drift test structurally unable to catch either.
Full findings in `dev_docs/pull_requests/2026/17-css-sources-callback/CLAUDE_REVIEW.md`.

### Fixed
- **Tailwind purged every class used only in billing's templates from host builds.** This module never implemented `css_sources/0`, so core's `:phoenix_kit_css_sources` compiler — which guards on `function_exported?/3` and emits nothing for a module that doesn't export it — wrote no `@source` line for the package. Nothing errored; the admin billing pages simply rendered without their responsive and variant utilities. Billing was the only PhoenixKit module missing the callback (PR #17).
- **The `PhoenixKit.Modules.Billing` compat shim still had the bug.** The shim re-exports the module surface under the pre-migration namespace, and a host can register it: `ModuleDiscovery` merges beam-scanned modules with `config :phoenix_kit, modules: [...]` — the very fallback core's zero-sources error message recommends. `css_sources/0` was not delegated, so hosts on that path kept the purged bundle. `notification_types/0` was missing for the same reason, which silently dropped billing's whole notification tree (`billing`, `invoices`, `your_billing`) from the registry.

### Changed
- The compat drift test now guards **both** directions. It previously asserted only that nothing the shim delegates has vanished from the target, so a callback *added* to `PhoenixKitBilling` and not re-exported — exactly the two above — could never be flagged. Closes the "no compat-module drift tests" item deferred in AGENTS.md.
- `css_sources/0`'s regression test now also asserts against `Application.get_application/1` rather than only a repeated literal, so a package rename fails the test instead of quietly emitting an `@source` for a directory that isn't there.
- `notification_types/0` carries `@impl PhoenixKit.Module`; it is a declared optional callback, not the duck-typed hook its doc described.
- AGENTS.md's "Tailwind CSS Scanning" section asserted this module implemented `css_sources/0` from the initial scaffolding commit onward, while the code never did — the doc confirmed the callback to anyone who checked it instead of exposing the gap. Rewritten with the real mechanism (a Mix compiler regenerating `assets/css/_phoenix_kit_sources.css`, not the installer writing `app.css`), an explicit note that the callback fails open, and a warning not to copy core's `@source_root` path-dep example here — this module's callback lives one directory shallower, so `Path.join(__DIR__, "../..")` would resolve to `deps/` and emit an `@source` over the entire dependency tree.

## [0.5.2] - 2026-08-05

Post-merge review of PR #15 (permissions, notifications, provider payments) and PR #16 (live subscriptions search). PR #15 fixed `record_payment/3` so provider-driven payments finally insert — which meant both of its production callers executed their success paths for the first time, and neither survived it. Full findings in `dev_docs/pull_requests/2026/15-permissions-notifications-payment-fixes/CLAUDE_REVIEW.md` and `.../16-subscriptions-live-search/CLAUDE_REVIEW.md`.

### Fixed
- **Subscription renewals could charge a customer up to three times.** `SubscriptionRenewalWorker` passes the provider's `%ChargeResult{}` struct as `provider_data`, and Ecto lets a struct through both `cast` and `dump` on a `:map` column — the failure only surfaces in the JSON encoder, as a **raise** from inside the repo transaction, i.e. *after* the card has been charged. The exception escaped `attempt_renewal/2`'s `with` (an `else` clause does not match exceptions), so the Oban job crashed instead of moving the subscription to `past_due`, and each retry created another invoice and charged the card again. `provider_data` is now sanitized to a plain, JSON-safe map at the context boundary, where providers' result structs arrive.
- **Every successful provider webhook payment raised `KeyError`.** `WebhookProcessor` read `.status` off `record_payment/3`'s return value, which is a `%Transaction{}` — a schema with no `:status` field. The payment committed, the webhook then 500'd, no receipt was generated, and the provider retried a charge that had already been recorded. Unreachable until provider payments started inserting at all.
- **The webhook status gate and `Invoice.payable?/1` disagreed.** `validate_invoice_status/1` admitted `"draft"`, which `record_payment/3` now rejects as `:not_payable`, so a draft invoice passed the processor's gate only to have its payment dropped downstream. It now delegates to `Invoice.payable?/1` so the two cannot drift.
- **`mark_invoice_paid/2` could commit a paid status without its ledger row.** A failed settlement insert was discarded with `_ =` rather than rolling the transaction back — the exact inconsistency that transaction exists to close. It now also takes the same `FOR UPDATE` row lock `record_payment/3` relies on, without which a concurrent mark-paid and payment could together record more than the invoice bills.
- **Every customer notification linked to a route that does not exist.** `/dashboard/invoices/<uuid>` is registered nowhere; `user_dashboard_tabs/0` exposes `orders` and `billing-profiles`. Customer invoice and payment notices now link via `Paths.user_orders/0`.
- **`billing.payment_failed` was a registered notification nothing could emit.** Notification sends stopped at the admin LiveView, so the provider paths recorded payments and failures silently. `payment_received/2` and `payment_failed/2` are now emitted from the webhook processor and the renewal worker.
- **A partial payment was announced as the invoice total** — `payment_received` formatted `invoice.total`, so 50-of-500 read as *"Payment received — 500.00 EUR"*. It now reports the amount actually recorded.
- **A decline reason could be truncated mid-codepoint.** `binary_part/3` cuts at a byte offset; a localized provider message split that way is invalid UTF-8 and is rejected by both Postgres and the JSON encoder, so the notification reporting a failed payment failed itself.
- **Back-button behaviour on the orders, invoices and transactions lists.** All three have debounced live search but pushed a history entry per typing pause, so Back walked the query backwards a few characters at a time. They now use the `replace: true` that PR #16 applied to subscriptions.

### Changed
- `Web.Authz`'s moduledoc described the e-commerce module (`"shop"` key, "carts carry customer contact details"); it now describes billing.
- `snapshot_refreshable?/1`'s doc claimed an in-place billing-profile edit refreshes a draft order's snapshot. It does not — only a profile *switch* is reconsidered, at any status or policy. The doc now states the actual scope.
- `mix.lock` pruned of eight unused entries (`igniter`, `sourceror`, `spitfire` and friends) left behind by the dependency refresh in `19525d0`, which had `mix precommit` failing on `deps.unlock --check-unused`.

### Added
- Regression coverage for the two defects above that a DB-backed test could reach: a provider result **struct** recorded as `provider_data`, and mark-paid keeping status and ledger row in one transaction.
- `test/phoenix_kit_billing/notification_contracts_test.exs` — DB-free contract tests: every registered notification action has a producer, every customer link resolves to a tab `user_dashboard_tabs/0` registers, and decline reasons truncate on a character boundary.
- `Paths.user_orders/0` and `Paths.user_billing_profiles/0` for the customer-facing routes this module registers.

## [0.5.1] - 2026-06-08

No consumer-facing changes — the published surface (declared `{:phoenix_kit, "~> 1.7"}` and behaviour) is identical to 0.5.0. This release refreshes dependencies and adds local-development tooling.

### Changed
- **Dependencies refreshed** (`mix.lock`): `phoenix_kit` 1.7.131 → 1.7.133, plus transitive bumps (`bandit` 1.11.1 → 1.12.0, `req` 0.5.18 → 0.6.1, `tesla` 1.18.3 → 1.20.0, `etcher` 0.6.5 → 0.6.6, `fresco` 0.6.3 → 0.7.1, `spitfire` 0.3.12 → 0.3.13). No declared requirement changed; `mix.lock` is not part of the published package.

### Added
- **Local cross-repo development tooling.** A `pk_dep/3` helper in `mix.exs` lets `phoenix_kit*` deps resolve to a local checkout via `<APP>_PATH` (e.g. `PHOENIX_KIT_PATH=../phoenix_kit mix test`) without altering the published Hex pin — unset resolves exactly as before. An exported-but-empty var falls back to the published pin rather than building a broken `path: ""` dep. Documented in `AGENTS.md`.

## [0.5.0] - 2026-06-05

### Security
- **Payment-method ownership is now enforced in the context.** `create_subscription/2` and `update_subscription/2` reject a `payment_method_uuid` that isn't one of the subscription user's own *active* methods (`{:error, :payment_method_not_usable}`), instead of relying on the changeset's foreign-key check alone (which only proves the row exists). Previously the guard lived only in the admin `SubscriptionForm`, so any other caller could attach another user's or an inactive/removed payment method. The form retains a fast UX pre-check.

### Fixed
- **Subscription edit-save dropped payment-method changes.** Edit mode only ran `change_subscription_type/2`, and the payment-method selector was hidden behind `@live_action != :edit` so the field couldn't be changed at all. The selector now renders in edit mode and a changed `payment_method_uuid` is persisted via `update_subscription/2` (type changes still route through `change_subscription_type/2` so its broadcast fires).
- **`list_payment_methods/2` silently ignored the `status:` option.** Callers passing `status: "active"` worked only by the `active_only` default; `status:` was never inspected. It now honours an explicit `status:` (exact-status filter) with `active_only` (default `true`) as the fallback.
- **Invoice-less transaction rows** were `cursor-pointer` and navigated to a broken `/invoices/` URL; rows are now clickable only when an invoice exists.

### Changed
- `format_company_address/1` made pure — dropped the dead `company_info \\ nil` impure default (the argument is now required); the compat delegate's arity matches.
- `permission_metadata` billing icon `💰` → `hero-banknotes` to match the billing tabs.
- DRY'd the 13 `Tab.new!` calls behind a private `billing_tab!/1` helper.

### Tests
- Added `compat_delegate_test` (asserts every `compat/*.ex` delegate is `function_exported?` on its target at the same arity), `list_payment_methods/2` scoping and `status:`-filtering tests, and context-level payment-method guard reject-path tests (these short-circuit before any insert, so they run without the core `subscription_type_uuid` skip).

## [0.4.0] - 2026-06-04

### Added
- **Activity logging** (`PhoenixKitBilling.Activity`) — a guarded LiveView-layer wrapper around `PhoenixKit.Activity.log/1`, invoked on every admin mutation (orders, invoices, currencies, subscriptions, subscription types, billing profiles, and payment/refund/send actions). Logging failures never crash the caller, and only PII-safe metadata (uuids, status strings, amounts, currency codes, counts) is recorded.
- **Centralized error messages** (`PhoenixKitBilling.Errors`) — maps the error atoms returned by contexts, providers, and webhook handlers to gettext-backed, extractable human-readable strings. All admin flash/error messages now route through `Errors.message/1` instead of `inspect/1`, so users no longer see raw atoms like `:has_active_subscriptions`. Also formats `%Ecto.Changeset{}` reasons.
- **Webhook retry cap** — `WebhookProcessor` now stops reprocessing an event once `WebhookEvent.max_retries_exceeded?/1` is true (≥5 attempts) and the controller acknowledges it with HTTP 200 so providers stop redelivering an intentionally-abandoned event.
- Full DB + LiveView test harness (DataCase/LiveCase, test endpoint/router/layouts) and ~230 new tests across schemas, contexts, regressions, activity logging, and LiveView smoke/validation.

### Fixed
- **Webhook processing crashed on every event.** `upsert_webhook_event/1` used `Access` bracket syntax on a `%Providers.Types.WebhookEventData{}` struct (no `Access`), raising `UndefinedFunctionError` so the controller returned 400 and no event was ever processed. Now reads the field via `Map.get/2`.
- **Stripe was unreachable from the admin UI.** The UI saves the secret to `billing_stripe_secret_key` but `Stripe.get_config/0` read `billing_stripe_api_key`, so `available?/0` was always false and checkout returned `:provider_not_available`. Now reads `billing_stripe_secret_key` with a fallback to the legacy key, and `available?/0` always returns a boolean.
- **`unique_constraint` names didn't match the DB indexes** for `webhook_events`, `currencies`, `subscription_types`, and `payment_methods`, so duplicate inserts raised `Ecto.ConstraintError` instead of returning `{:error, changeset}`. For `WebhookEvent` this broke idempotency (a duplicate delivery surfaced as `:processing_error` instead of `:duplicate_event`). Names pinned to the actual indexes.
- **Receipts were never sent after a webhook payment.** The webhook path called `send_receipt/2` on an invoice without a `receipt_number` (the number is stamped only on the struct returned by `generate_receipt/1`), so it always returned `{:error, :receipt_not_generated}`. The processor now sends from the receipt-bearing struct.
- `extend_subscription` crashed (`FunctionClauseError`) when `current_period_end` was nil; it now reports a friendly error instead.
- `extend_subscription` now derives the extension from the subscription type's billing period rather than a hardcoded 30 days; `update_subscription/2` filters to a non-lifecycle field allowlist (status changes go through cancel/pause/resume); subscription status actions update in place instead of redirecting.

### Changed
- Subscription-type, billing-profile, and order forms migrated to core `<.input>`/`<.select>`/`<.textarea>` components with `assign_form/2` so inline errors render on validate.
- `SubscriptionType.billing_period_days/1` and `next_billing_date/2` gained catch-all clauses (fall back to a monthly cadence) instead of raising on an unexpected interval.
- Stripe provider moduledoc corrected to document the real `PhoenixKit.Settings`-based configuration; the provider talks to the Stripe REST API over `Req`.
- Upgraded locked dependencies; added a test-only `lazy_html` dependency for `Phoenix.LiveViewTest`.

## [0.3.2] - 2026-05-25

### Changed
- **Internationalized the billing admin UI.** Every user-visible string across the admin pages (dashboard, billing settings, payment providers, currencies, subscription types & subscriptions, billing profiles, orders, invoices, transactions) now routes through the per-module `PhoenixKitBilling.Gettext` backend, with full English, Russian, and Estonian catalogues. Print templates (invoice/receipt/credit-note/payment-confirmation) intentionally remain on `PhoenixKitWeb.Gettext` due to their legal-formatting concerns.
- Moved page-level filters, search, clear-filters, and refresh controls into the table toolbar row (`:toolbar_title` / `:toolbar_actions`) for Subscriptions, Billing Profiles, Currencies, Transactions, Invoices, and Orders, grouping related controls and freeing vertical space.
- Upgraded locked dependencies (`ecto`/`ecto_sql` 3.14, `phoenix_kit` 1.7.120, `req` 0.5.18, `etcher`, `fresco`, `ex_doc`, `hammer`). No change to declared version requirements.

### Fixed
- `SubscriptionHelpers.format_interval/2` returned hardcoded English ("Monthly", "Every 3 months", …) and is rendered on six already-localized subscription pages, so it leaked English under `ru`/`et`. It now uses `gettext`/`ngettext` with complete en/ru/et plural forms. (The catalogue drift test could not catch this because the strings were never `gettext` msgids.)

## [0.3.1] - 2026-05-18

### Fixed
- `PhoenixKitBilling.create_checkout_session/3` was unusable — every call crashed:
  - It called `Providers.create_checkout_session/2` with a hand-built options map in the invoice position, so the provider received an empty `opts` keyword list and raised `KeyError` on `success_url`. It now forwards the real `%Invoice{}` struct and passes `opts` through, with `:cancel_url` defaulting to `:success_url`. The provider already derives amount, currency, line items and metadata from the invoice.
  - On success it wrote `checkout_session_id` / `checkout_url` via `Ecto.Changeset.change/2`, but neither field exists on the `Invoice` schema, raising `ArgumentError: unknown field`. Checkout session details are now recorded under `invoice.metadata["checkout"]` (`provider_session_id`, `url`, `provider`, `created_at`); persistence is best-effort and a failed update no longer discards the live session URL returned to the caller.

## [0.3.0] - 2026-05-18

### Added
- **EveryPay payment provider** (`PhoenixKitBilling.Providers.EveryPay`) — EveryPay AS (Baltics) gateway, API v4. Supports one-off hosted-page payments, charging saved card tokens for renewals (MIT), and refunds. Registered as the `:everypay` provider and the `everypay` payment-option code.
- EveryPay callback endpoint `POST /webhooks/billing/everypay`. EveryPay v4 callbacks are unsigned, so the handler re-fetches the authoritative payment record from the API and acts only on that — a forged callback body cannot change billing state.
- EveryPay configuration panel on the Payment Providers admin page (API username/secret, processing account name, test/live mode).

## [0.2.0] - 2026-05-12

### Added
- `PhoenixKitBilling.Plugs.CacheBodyReader` — body reader for `Plug.Parsers` that stashes the raw request body on `conn.assigns.raw_body` for `/webhooks/billing/*` paths so provider signatures can be verified. Required for webhook signature verification to function (see install instructions).
- Live updates on the invoice detail page: subscribes to invoice + transaction PubSub events and refreshes when payments or refunds land.
- Line-item validation on the `Invoice` changeset (name, positive quantity, total).
- Per-subscription `unique` key on `SubscriptionRenewalWorker` so concurrent enqueues for the same subscription collapse correctly.

### Changed
- **Webhook processor:** refunds are now actually recorded via `Billing.record_refund/3` (previously just logged), with handling for `:exceeds_paid_amount`. Idempotency now uses an upsert that distinguishes new / retry / already-processed events, and stack traces are formatted with `Exception.format/3`.
- **Subscription renewal worker:** batch runs now fan out into one job per subscription instead of processing inline, so a single bad subscription cannot poison the whole daily run and the per-subscription unique key + row lock apply correctly.
- **Subscription dunning worker:** fixed off-by-one in max-attempts comparison — a subscription is now cancelled when the *next* attempt would exceed the cap, and the next retry is only scheduled when a future attempt is still allowed.
- **LiveView mount/handle_params split:** moved DB reads out of `mount/3` and into `handle_params/3` for `BillingProfileForm`, `OrderForm`, `Subscriptions`, and `InvoiceDetail` (mount runs twice — once for the dead render and once on connect — so queries belong in `handle_params`).
- **Webhook controller:** logs an explicit, actionable error when `raw_body` is missing from `conn.assigns` instead of silently failing.

### Required action for host applications
Wire the new body reader into your `Endpoint`'s `Plug.Parsers` (see `PhoenixKitBilling.Plugs.CacheBodyReader` moduledoc and the updated install task output for the exact snippet). Without it, webhook signature verification cannot run and webhook requests will be rejected.

## [0.1.5] - 2026-05-08

### Added
- Per-module Gettext backend (`PhoenixKitBilling.Gettext`) with `en`/`ru`/`et` catalogues for all admin sidebar tab labels. Requires `phoenix_kit` release that ships the `gettext_backend` Tab API ([BeamLabEU/phoenix_kit#522](https://github.com/BeamLabEU/phoenix_kit/pull/522)); on older releases tabs render raw English (graceful degradation).

## [0.1.4] - 2026-04-06

### Added
- Add `version/0` callback to display package version on modules page
- Add `module_stats/0` for admin module card (orders, invoices, currencies)
- Expand compat module with full delegation list

### Changed
- Migrate `CountryData.get_company_info` / `get_bank_details` to `Organization` module
- Move `format_company_address/1` to own module for better testability
- Updated permission metadata and icon

## [0.1.3] - 2026-03-30

### Added

- Public tax rate API: `tax_enabled?/0`, `get_tax_rate/0`, `get_tax_rate_percent/0` for cross-module use
- Compat delegates for tax rate API and `get_config/0` in `PhoenixKit.Modules.Billing`

### Fixed

- `get_tax_rate_percent/0` now respects `tax_enabled?` flag
- `get_tax_rate/0` handles non-numeric settings values without crashing
- `get_config/0` uses `tax_enabled?/0` instead of inlining the check

## [0.1.2] - 2026-03-30

### Added

- Subscription edit mode with status management (pause/resume/cancel) and plan type change
- Admin detail/form routes via `admin_routes/0` and `admin_locale_routes/0`
- `table_default` component with card/table toggle across all list pages
- Dropdown menus (`table_row_menu`) on all list pages replacing inline action buttons
- Subscription schema fields: `plan_name`, `price`, `currency`, `provider`, `provider_subscription_id`, `last_renewal_error`, `belongs_to :user`
- Backward-compatible compat modules for `PhoenixKit.Modules.Billing.*` namespace
- Shared `SubscriptionHelpers` module for `status_badge_class/1` and `format_interval/2`
- Confirmation dialogs on destructive subscription actions (pause, cancel)

### Fixed

- Webhook routes now use `phoenix_kit_api` pipeline (was `api`)
- PaymentMethod schema field mismatch: `label` → `display_name` to match DB column
- Removed `try/rescue` blocks in subscription form that were masking the schema mismatch
- Hardcoded `"EUR"` fallback in `create_subscription` now uses `billing_default_currency` setting
- Added `last_renewal_error` to subscription changeset cast list
- Cancel flash message in edit form now correctly says "will be cancelled at period end"

### Changed

- Refactored `admin_locale_routes/0` to share `build_admin_routes/1` with `admin_routes/0`
- Removed duplicate `alias Routes` declarations in subscription LiveViews

## [0.1.1] - 2026-03-29

### Changed

- Restructured to flat `lib/phoenix_kit_billing/` layout with `PhoenixKitBilling` namespace
- Added `.gitignore` for clean repository tracking

### Fixed

- Sorted alias declarations alphabetically across 33 files to satisfy Credo strict mode

## [0.1.0] - 2026-03-28

### Added

- Initial billing module with PhoenixKit.Module behaviour
- Multi-currency support with exchange rates
- Billing profiles for individuals and companies
- Order management with line items and status tracking
- Invoice generation with receipt functionality (draft → sent → paid/overdue/void)
- Transaction tracking with refunds and credit notes
- Subscription management with renewal cycles and dunning
- Subscription type definitions (pricing, intervals, trial periods)
- Payment provider architecture (Stripe, PayPal, Razorpay)
- Internal subscription control (subscriptions managed in DB, not by providers)
- Webhook processing for all supported providers
- Oban workers for subscription renewals and dunning
- PubSub events for real-time LiveView updates
- Admin LiveViews: dashboard, orders, invoices, transactions, subscriptions, billing profiles, currencies, settings
- User dashboard: My Orders, Billing Profiles
- Print views: invoice, receipt, credit note, payment confirmation
- Centralized path helpers via Paths module
- Install mix task
