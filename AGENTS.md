# AGENTS.md

Guidance for AI agents working on `phoenix_kit_billing`.

## Overview

Billing for PhoenixKit: currencies, billing profiles, orders, invoices,
transactions and credit notes, subscriptions and subscription types, payment
methods and provider integrations. Subscriptions run on **internal control** —
they live in this module's tables and providers only collect money. Ships admin
LiveViews for every entity, two customer pages, print views, provider webhook
endpoints, and Oban workers for renewals and dunning.

- **Depends on:** `phoenix_kit` `>= 3.15.0 and < 4.0.0` (Hex). No sibling `phoenix_kit_*` deps.
  Runtime libraries: `phoenix_live_view ~> 1.1`, `phoenix ~> 1.7`,
  `ecto_sql ~> 3.13`, `oban ~> 2.20`, `uuidv7 ~> 1.0`, `stripity_stripe ~> 3.2`,
  `req ~> 0.5`, `gettext ~> 1.0`.
- **Consumed by:** `phoenix_kit_ecommerce` (hard dependency). `phoenix_kit_projects`
  picks up the "Customer billing" project extension by duck-typing
  `phoenix_kit_project_extensions/0` — neither package depends on the other.
- **Admin surface:** `Billing` tab at `/admin/billing` with subtabs Dashboard,
  Orders, Invoices, Transactions, Subscriptions, Subscription Types, Billing
  Profiles, Currencies, Payment Providers (`/admin/settings/billing/providers`);
  a settings tab at `/admin/settings/billing`; user-dashboard tabs "My Orders"
  (`/dashboard/billing-orders`) and "Billing Profiles"
  (`/dashboard/billing-profiles`). Both are also offered in the avatar
  dropdown (`Tab` option `user_menu:`), but only while the shop module is
  enabled — `user_menu_with_shop?/1` checks the `"shop"` key duck-typed.
- **Module key** `"billing"`; settings prefix `billing_`. `required_modules/0`
  returns `["emails"]` (invoice delivery).

## What this module does NOT do

- **No storefront.** Cart, checkout UI and catalogue pricing belong to
  `phoenix_kit_ecommerce`; this module owns the money objects it creates.
- **No provider-owned subscriptions.** Providers handle hosted checkout, saving
  a payment method, charging a saved method and refunds. Renewal schedules,
  trials, dunning and status live here.
- **No authorization in the context API.** `PhoenixKitBilling.*` context
  functions (and the `compat/billing.ex` re-exports) take no scope on purpose —
  hosts call them from controllers, workers and scripts under authority this
  package cannot know. Capability checks are bundled-UI policy in
  `PhoenixKitBilling.Web.Authz`. Ownership guards (billing-profile ownership,
  order-user scoping) stay in the context regardless; those are invariants, not
  UI policy.
- **No JavaScript beyond one small file.** No hooks, no inline `<script>`, no
  inline event handlers. `priv/static/assets/phoenix_kit_billing.js`
  (`js_sources/0`) is a delegated click listener for the print and copy
  buttons; see "Content-Security-Policy".
- **No provider credentials in `phoenix_kit_payment_provider_configs`.** That
  core-created table is adopted by this module's migration chain but no
  application code reads or writes it; credentials live in `phoenix_kit_settings`
  via `PhoenixKitBilling.Providers`.
- **No floats for money**, ever.

## Commands

```bash
mix deps.get
createdb phoenix_kit_billing_test          # once; DB-backed tests are tagged :integration and auto-skip without it
mix test
mix precommit                # compile --warnings-as-errors + format + credo --strict + dialyzer; run before every commit
```

`phoenix_kit*` deps resolve from Hex. To run against a local checkout, export
`<APP>_PATH` (the dep's app name upper-cased plus `_PATH`); `pk_dep/3` in
`mix.exs` swaps the Hex pin for a `path:` dep at resolve time. Unset means the
Hex pin, so `mix hex.publish` is unaffected. Run `mix deps.get` with the var
exported before the first `mix test` (a stale lock aborts on the optional
`igniter` dep), and never commit a hand-edited `path:` tuple.

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix deps.get && PHOENIX_KIT_PATH=../phoenix_kit mix test
```

`mix precommit` here also runs `deps.unlock --check-unused` and `mix hex.audit`
before the quality chain. `mix quality` / `mix quality.ci` run the quality chain
alone.

## Conventions

- **Module key `"billing"`** in every callback. Tab ids are prefixed
  `:admin_billing`, `:admin_settings_billing` and `:dashboard_*`; URL segments
  use hyphens (`billing/subscription-types`), never underscores.
- **Paths come from `PhoenixKitBilling.Paths`.** Never hardcode a URL in a
  LiveView, controller or template; use `Paths` for this module's pages and
  `PhoenixKit.Utils.Routes.path/1` for cross-module links (it applies the host's
  URL prefix and locale segment).
- **Routing split.** List pages are auto-generated from the `live_view:` field on
  `admin_tabs/0` entries. Detail, form and print routes are declared in
  `Web.Routes.admin_routes/0` and `admin_locale_routes/0` (same route list, `_locale`
  route-name suffix) — a path is registered by one mechanism or the other, never
  both. Public webhook routes and the public payment page (`/billing/pay/:token`,
  both URL shapes in one `live_session`) come from `Web.Routes.generate/1`, reached
  through `route_module/0`. A host never hand-registers any of them.
- **LiveViews use `use Phoenix.LiveView`** plus `use Gettext, backend:
  PhoenixKitBilling.Gettext` and explicit imports of the core components they
  need (`PhoenixKitWeb.Components.Core.*`). They do not use the `PhoenixKitWeb`
  macro and do not wrap templates in `LayoutWrapper` — admin chrome comes from
  core's route wiring. Assigns available in admin pages:
  `@phoenix_kit_current_scope`, `@current_locale`, `@url_path`. The one exception
  is the public payment page `Web.GuestInvoice`: it has no admin chrome, so it wraps
  itself in `LayoutWrapper.app_layout`, as bookings' public pages do.
- **Gettext:** own backend `PhoenixKitBilling.Gettext` over `priv/gettext`
  (`en`, `et`, `ru`, `uk`, `de`, `fr` — `de`/`fr` are mostly untranslated:
  they cover the shared billing profile form and the strings of a few later
  features). `billing_tab!/1` injects `gettext_backend:` and
  `gettext_domain: "default"` into every `Tab.new!/1` call, so tab labels
  localize. `priv/gettext/default.pot` is **maintained by hand** — tab labels are
  plain strings inside `Tab.new!(label: ...)` and `mix gettext.extract` cannot
  see them. Add the msgid to the `.pot`, then `mix gettext.merge priv/gettext
  --no-fuzzy`, for a new tab label and for a new `gettext/1` call alike
  (`pot_drift_test.exs` fails on either). Without `--no-fuzzy`, the merge fills a
  new msgid with the translation of a similar one and marks it fuzzy.
- **JS hooks: none.** If one is ever needed, prefer a core hook; ship your own
  only in `priv/static/assets/phoenix_kit_billing.js` (declared by
  `js_sources/0`, global `PhoenixKitBillingHooks`) under a namespaced name.
  Never register a hook from an inline `<script>` — morphdom does not
  execute inserted script tags, so the hook vanishes on LiveView navigation.
- **`css_sources/0` returns `[:phoenix_kit_billing]`.** Core's
  `:phoenix_kit_css_sources` compiler collects it from every discovered module and
  regenerates the host's `assets/css/_phoenix_kit_sources.css`, emitting
  `@source "../../deps/phoenix_kit_billing";`. Without the callback Tailwind never
  scans this package and purges every class unique to it. The bare app-name atom
  already covers path deps — the compiler reads the host's dep tuple.
- **`enabled?/0` rescues and returns `false`** (the database may not be up).
- **Activity logging goes through `PhoenixKitBilling.Activity`**, at the LiveView
  layer, on the `{:ok, _}` branch of a successful mutation — never inside context
  functions, which stay pure and scope-less (one exception:
  `assign_order_user/3` logs `billing.order_user_assigned` itself, with no
  `target_uuid`, because hosts call it from sign-in code and workers). The wrapper adds the module key
  and the actor role to core's `PhoenixKit.Activity.log/3`, which never
  raises; the actor and role come from `PhoenixKitWeb.Actor`.
  Actions read `billing.<resource>_<verb>`. **PII rule:** log uuids, statuses,
  amounts, currency codes, document numbers and counts only — never email, phone,
  names, card data, tokens or free text.
- **Audit actions are not notify actions.** `Activity.log/1` auto-derives
  notifications from registered actions, so audit rows use distinct strings
  (`billing.invoice_issued_audit` and friends). Reusing a notify action in an
  audit row delivers a duplicate on top of the explicit fan-out.
- **Sub-permissions are re-checked in the UI.** Core's route gate admits anyone
  holding base `"billing"`. Every mutating event handler re-checks the specific
  capability through `Web.Authz`. Every detail, form and print page has no tab
  (so core admits any `"billing"` holder) and calls `Authz.authorize_mount/3` with
  the sub-key of its list tab — a new such page must too. The base Dashboard
  shows a section only to the holder of the sub-key that gates those records.
  `Authz.can?/2` fails closed on an absent or malformed scope. Background jobs are
  authorized at enqueue time by the LiveView that starts them; the workers
  themselves run without a scope by design.
- **Providers must never default a currency.** A caller that omits `:currency`
  gets a raise, not a fallback. `PhoenixKitBilling.Providers.@providers` is the
  registry to sweep when a rule applies to "every provider", and
  `test/phoenix_kit_billing/providers/currency_required_test.exs` enumerates it
  and fails until a newly added provider is classified `:requires_currency` or
  `{:exempt, reason}`. EveryPay is the one exempt case: it charges in the currency
  fixed by the processing account and sends no currency field.
- **Money is `Decimal`.** Schemas use UUIDv7 primary keys
  (`@primary_key {:uuid, UUIDv7, autogenerate: true}`) and every table-backed
  schema does `use PhoenixKit.SchemaPrefix`.
- **Async billing work runs on Oban** (renewal, dunning and durable event workers),
  all on the `:billing` queue, which `oban_queues/0` declares: a worker on an
  undeclared queue waits forever and nothing fails. The daily renewal run is
  declared through `oban_crons/0`, and its batch clause does nothing while billing
  is disabled (the cron entry stays in a host's config). Never spawn a
  bare `Task` for it.
- **Config lives in PhoenixKit Settings**, not application env; read it through
  `PhoenixKitBilling.get_config/0` and friends. Provider registration is automatic
  (`ApplicationIntegration.register/0` from `Supervisor.init/1`); a host configures
  nothing by hand.
- **`CoreCompat` is the inventory of what core owes this package.** When core
  moves an API, update the call sites and the `CoreCompat` list in the same commit.
  Never delete an entry to make the suite green.
- **The compat shim delegates in both directions.** `compat/billing.ex` redefines
  the legacy `PhoenixKit.Modules.Billing` namespace; core resolves callbacks with
  `function_exported?/3` against whichever module a host registered, so a delegate
  missing there is silent.

### Landmines

- **Tab labels never reach the `.pot` automatically.** A new tab renders in raw
  English under `ru`/`et`/`uk` unless you add the msgid by hand; `pot_drift_test.exs`
  fails when you forget.
- **Losing `css_sources/0` or a compat delegate is silent** — both are resolved
  with `function_exported?/3`, so the symptom is Tailwind purging billing classes
  or notifications disappearing from a host, far from the cause.
  `compat_delegate_test.exs` guards both directions.
- **Do not copy core's path-dep `@source_root` example verbatim.** It assumes the
  callback lives at `lib/<app>/<app>.ex`. Here it lives in
  `lib/phoenix_kit_billing.ex`, so `__DIR__` is `<pkg>/lib` and `../..` resolves to
  `deps/` — an `@source` over the whole dependency tree.
- **Webhooks need the host's raw body.** Without
  `PhoenixKitBilling.Plugs.CacheBodyReader` in the host's `Plug.Parsers`, every
  provider webhook returns `400` with `:no_raw_body` before processing — see
  Architecture below.

## Content-Security-Policy

The package has to work on a host whose policy allows inline code by nonce only
(`script-src 'self' 'nonce-…'`; core's `guides/content-security-policy.md`).
The nonce comes from core's `PhoenixKitWeb.CSP`, which every admitted core (3.15.0
and later) ships.

- **Every inline `<style>` (and `<script>`, should one ever appear) carries
  `nonce={PhoenixKitBilling.Web.CSP.nonce(:style)}`.** The helper returns core's
  `PhoenixKitWeb.CSP.nonce/1`, `nil` when the host sets none, which renders no
  attribute.
- **No inline event handlers** (`onclick=`, `onsubmit=` …): no nonce covers an
  attribute. Use a `phx-` binding where LiveView can do it. What needs the browser
  goes into `priv/static/assets/phoenix_kit_billing.js`, one delegated click
  listener keyed on this package's own attributes: `data-pkb-print` (prints the
  page) and `data-pkb-copy="text"` (copies the text). Not core's `data-pk-*`:
  core has no print handler, and both behaviours stay in one file under one test.
  A new behaviour gets a new `data-pkb-*` attribute there and a case in
  `test/js/billing_handlers_test.cjs`.
- The file reaches the page through core's `:phoenix_kit_js_sources` compiler
  (the host's `phoenix_kit_modules.js`). It is hand-written, has no build step,
  and must survive being loaded twice.
- `test/phoenix_kit_billing/web/csp_inline_tags_test.exs` fails on an inline tag
  without the nonce and on an inline handler in `lib/` or the JS file;
  `csp_markup_test.exs` pins the rendered attributes; `test/js_handlers_test.exs`
  runs the JS tests under `mix test` (skipped without node).
- Out of scope: inline `style="…"` attributes (a host keeps
  `style-src-attr 'unsafe-inline'`), and e-mail bodies.

## Architecture

A library, not a standalone Phoenix app: a `PhoenixKit.Module` implementation
that core auto-discovers by scanning `.beam` files at startup.

```
lib/phoenix_kit_billing.ex               # PhoenixKit.Module behaviour + main context
lib/phoenix_kit_billing/
├── activity.ex                          # Activity-log wrapper (module key + actor role)
├── application_integration.ex           # Provider registration at boot
├── checkout_closing.ex                  # Closes an invoice's open checkout when money is taken another way
├── core_compat.ex                       # Declared core API surface + boot report
├── document_branding.ex                 # Logo + footer text for printed documents and emails
├── email_defaults.ex                    # Default invoice/receipt email copy
├── errors.ex                            # Atom errors -> gettext strings
├── events.ex                            # PubSub broadcasts
├── gettext.ex                           # Module gettext backend
├── invoice_events.ex                    # Durable paid/refunded/voided hook for other modules (Oban)
├── invoice_event_handler.ex             # Optional behaviour for those handlers
├── invoice_links.ex                     # Signed links to an invoice's public payment page
├── migrations.ex                        # Module-owned migration chain
├── notifications.ex                     # Audience resolution + copy for core notifications
├── order_events.ex                      # Durable paid/refunded/cancelled/reinstated hook for other modules (Oban)
├── paths.ex                             # Centralized URL helpers
├── provider_refunds.ex                  # refund_at_provider/3: refund at the provider, then book it
├── supervisor.ex                        # Registers providers, logs the CoreCompat report
├── compat/                              # Legacy PhoenixKit.Modules.Billing delegates
├── mix_tasks/                           # phoenix_kit_billing.install
├── plugs/cache_body_reader.ex           # Raw-body cache for webhook signatures
├── providers/                           # Provider behaviour (15 callbacks; `detach_payment_method/1`, `expire_checkout_session/1`, `closable_checkout_session?/1`, `refunded_total/1` and `/2`, and `refund_made?/2` optional), registry, 4 impls, types
├── schemas/                             # 11 Ecto schemas
├── utils/                               # IBAN data, webhook_processor.ex
├── workers/                             # Oban: subscription renewal, dunning, invoice and order events; subscription_charge.ex is what signup and the two subscription workers share
└── web/
    ├── routes.ex                        # generate/1 (webhooks) + admin_routes/0 + admin_locale_routes/0
    ├── webhook_controller.ex            # stripe / paypal / razorpay / everypay actions
    ├── authz.ex                         # Sub-permission checks for the bundled LVs
    ├── <entity>.ex / <entity>_form.ex   # Admin LiveViews (list, form, detail)
    ├── *_print.ex                       # Invoice, receipt, credit note, payment confirmation
    │                                    #   (shared parts: components/print_document.ex)
    ├── project_billing_live.ex          # "Customer billing" project-extension tab
    ├── guest_invoice.ex                 # Public payment page /billing/pay/:token (no login)
    └── components/                      # CurrencyDisplay, status badges, settings tabs, subscription helpers, BillingProfileFields (shared billing profile form fields)
```

### Schemas and tables

| Schema | Table | Notes |
|---|---|---|
| `BillingProfile` | `phoenix_kit_billing_profiles` | Individual and company details, address, tax ID, IBAN |
| `Order` | `phoenix_kit_orders` | Line items, status, billing snapshot, frozen `base_currency`/`exchange_rate`/`base_total` |
| `Invoice` | `phoenix_kit_invoices` | Generated from an order; receipt generation |
| `Transaction` | `phoenix_kit_transactions` | Payments, refunds, credit notes |
| `Subscription` | `phoenix_kit_subscriptions` | Renewal cycle, dunning state |
| `SubscriptionType` | `phoenix_kit_subscription_types` | Plan pricing, interval, trial |
| `PaymentMethod` | `phoenix_kit_payment_methods` | Saved provider methods |
| `PaymentOption` | `phoenix_kit_payment_options` | Checkout options |
| `Currency` | `phoenix_kit_currencies` | Rates, `is_default`, `rounding_rule`, `rate_updated_at` |
| `WebhookEvent` | `phoenix_kit_webhook_events` | Provider event log |
| `NumberSequence` | `phoenix_kit_billing_number_sequences` | Counter behind order, invoice, receipt and transaction numbers, one row per (scope, year); created by V7 |

Invoice status workflow: `draft → sent → paid`, with `sent → overdue → paid` and
`→ void` as the exits. `sent → overdue` is the daily renewal run's
(`SubscriptionRenewalWorker` batch calls `mark_overdue_invoices/0`, trash excluded). An invoice holding money is not voided
(`:invoice_has_payments`): it is refunded, and the refund that takes it to zero
voids it. A void first closes every checkout session recorded on the invoice without
`closed_at` (`metadata["checkout"]` and its `"earlier"`), past `expires_at` too, through
the provider's optional `expire_checkout_session/1`, outside the row lock: refused with
`:checkout_completed` when the customer paid through one (the invoice flagged, so a second
void with `void_under_review: true` goes through), with
`{:checkout_not_closed, reason}` while the provider cannot say
(`close_checkout: false` skips the step) and, three days past a session's expiry, with
`:payment_under_review`, the invoice flagged (`void_under_review: true` overrides). A
provider that cannot close sessions voids as before; a session recorded meanwhile goes
round again (three rounds, then `:checkout_reopened`). A void that is refused, before the
lock or under it, records as closed the sessions the provider confirmed closed
(`"closed_reason": "void_refused"`). A refund that voids a part-paid
invoice closes its recorded sessions after the commit; the refund stands whatever
they answer, and one paid through (or unanswered for three days past its expiry) is
flagged on the invoice for an admin.

**The open checkout and money taken another way** (`CheckoutClosing`).
`metadata["checkout"]` is the session handed out last; `["checkout"]["earlier"]`
keeps those it replaced that could not be closed (and those the customer completed,
until the payment is booked or an admin checked). Closed ones are dropped when the
next session is recorded. A charge of a saved method (signup, renewal, dunning)
first closes every recorded session without `closed_at` - **past its expiry too**,
since a session paid before it expired looks expired while its webhook is still on
the way - between the claim and the charge, only when a charge would follow.
**Only the provider's own word closes a session.** Switched off, keys that do not know
the session (`{:error, :checkout_not_found}`), a failed or crashing request, a provider
name the release does not know: all are "unknown", never "unpaid". While it cannot say,
the charge is put off (`{:ok, :checkout_open}`, no dunning attempt counted) for up to
three days past the session's expiry (the webhook redelivery window; a record without
`expires_at` counts 24 h from `created_at`), and after that the invoice is flagged
`payment_uncertain` (reason `:checkout_unanswered`) for an admin instead of being
charged - also a charge through another provider. The grace period keeps running while
a charge is put off. Before dunning ends a subscription over the attempt cap or the
grace period, the sessions are asked about once more: one paid through, or with no
answer, flags the invoice (`:checkout_completed` / `:checkout_unanswered`) and the
subscription stays past due (`cancel_at_period_end` ends it without asking). One the
customer already paid through is never charged: the invoice is flagged
`payment_uncertain` (reason `:checkout_completed`) until the webhook books the
payment, the provider reports it failed, or an admin checks. When the admin finds no
payment (`confirm_no_payment_taken/1`), a session still payable is closed at the
provider first: while it does not answer for one, the confirmation is refused
(`{:error, {:checkout_still_open, until}}`, at most until the page expires), and one that
turns out paid flags the invoice again. The records are then closed here, past-expiry
ones without asking, so that nothing waits for them again. The provider's own
`checkout.expired` (Stripe's `checkout.session.expired`; an expired session takes no
more money) ends a `:checkout_unanswered` wait too (`checkout_session_expired/2`), once
no session on record is open or unaccounted for - one at a provider that cannot close
sessions stays open and keeps the wait (one a later page replaced is marked replaced and
keeps nothing, though it can still be paid). It is noted in
`metadata["payment_uncertain_lifted"]` and the activity `billing.checkout_flag_lifted`,
and what follows "no payment was taken" follows. A flag of another reason stays, and so
does one when the event is about a session settled before (delivered again, or replaced).
The invoice is read again under its row lock before anything is flagged: a payment
the webhook booked, held or failed meanwhile leaves no flag. After a recorded payment
or a hold the sessions are closed outside any transaction, each waiting 5 s at most
(`:checkout_close_timeout_ms`); the record stands whatever the provider says, and a
failed close of a session not yet past its expiry is logged, kept as its
`close_failed_at` and sent to admins (`:checkout_not_closed`). Money recorded on an
invoice whose page was paid through as well, with nothing left due, is told to admins
(`:paid_through_page`). Before a new session is made, the recorded ones are closed:
one paid through stops the link (`:payment_under_review`, the invoice flagged). While
the provider cannot say about one, no new link is made: the live one is handed out
again if it still asks for what is due (`"amount_due"`, `"currency"` on the record),
else `:payment_service_unanswered`; three days past its expiry the invoice goes to an
admin. One the keys do not know, or whose provider is switched off or gone, does not stop
the link: it stays on record beside the new one, and a charge still asks about it. A call
made inside a caller's transaction closes nothing. A provider without
`expire_checkout_session/1` is charged as before.
Razorpay's session is a payment link: its id is recorded and the link is cancelled
to close it (a paid or part-paid link answers `:checkout_completed`, one the keys do
not know `:checkout_not_found`; a session recorded as an order id answers
`:not_supported`). Razorpay's `order.paid` names
the link's own order, not the link, so a paid link is closed by one more cancel
and read after the payment is booked. No new session is recorded on an
invoice under review, and `void_invoice/3` refuses one (`:payment_under_review`)
unless `void_under_review: true`.

**Refunds that move money.** `record_refund/3` only books; `refund_at_provider/3`
(`ProviderRefunds`) calls `Providers.create_refund/4` for the invoice's provider
payments (newest first, each up to what it took less the refunds recorded against
it) with an idempotency key, then books the refund under its own id with
`refunded_transaction_uuid`, `charge_id` and `payment_intent_id` in
`provider_data`, through `record_provider_refund/4` under the invoice lock. What
the webhook's running total already booked is not booked again, and vice versa; a
refund Stripe answers a retried key with (`Idempotent-Replayed`) is booked up to the
charge's running total (`refunded_total/1`), since the webhook may have booked it
between the attempts. PayPal gets the key as `PayPal-Request-Id`; EveryPay takes none. Razorpay gets its
SHA-256 as `X-Refund-Idempotency` and, the first 40 characters, as the refund's
`receipt`; a 400 there reads the payment's refunds back for that receipt before it
counts as a refusal, and is unknown when the list cannot be read in full, or says
the receipt is used while it is not in the list. An answer that does not say whether the refund was made is
`{:error, {:outcome_unknown, _}}`, from every provider: only an answer that says
no money moved is a plain error.

**Has this been refunded already** (`RefundHistory`, decided in `ProviderRefunds`
under the invoice lock, before anything is sent). The ledger rows are the answer:
each keeps the request's key and whose it is (`"request_key"`, `"key_source"`), the
part sent and the whole asked for; a row booked by the webhook or by hand that
settles an unresolved refund is stamped with them. A caller's own key found there
sends nothing (the recorded refund, `{:partially_refunded, [], {:remaining, _}}`,
`:refund_key_reused`, `:refund_failed_use_new_key` once every part of it failed).
Without one, or from the admin
dialog, an amount equal to a recorded refund's row, part or whole, however old,
sends nothing until `confirmed_another:` names the rows seen; a refund of
everything left is not held. Rows put back (`reversed_by_uuid`) count nowhere.

**A refund of unknown outcome** is marked on the invoice before the provider is
asked (`metadata["refund_pending"]`, `Invoice.refund_pending/1`; billing's own).
While the mark is there no other refund is sent (`:refund_unresolved`); the same
amount, part or whole, is the same request again, with the description and reason
and under the key already sent, and a caller's own key must be the stored one. It is
not sent: at EveryPay; at PayPal past 44 days; at Stripe past 23 hours unless the
charge's running total shows nothing the ledger does not name; for more than is still
paid, or on a void invoice; after another refund was recorded, until
`confirmed_repeat:` names the rows seen. It goes when the refund is on the ledger,
when a request sent once is refused, or an admin confirms on the invoice page that it
did not go through (`confirm_no_refund_made/2`: not within five minutes of the last
request, and not when the provider shows a refund the ledger lacks - by the running
total at Stripe and EveryPay, by `refund_made?/2` at Razorpay, where a failed refund is
not one; activity `billing.refund_not_made_confirmed`). By a total, "shows" means both
that it differs from what the ledger holds and that it is at least the part above the
rows that name the payment. EveryPay's total is the listed refunds or `initial_amount`
less `standing_amount`, the larger, in the payment's currency, else
`billing_everypay_account_currency`, else (for this check) the invoice's; without the
amounts it is unknown and the admin's word is taken. A repeat answered with a refund the
ledger already counts gets no row: the request is kept in `refunds_dismissed`, so the
next one under its key is not sent - unless a row already carries that key for the
payment, or, for a request without a key, has the refund's id or appeared during the
call with at least the amount sent. A caller's key stays when its request is called not made
(an entry `"not_made"` in `metadata["refunds_dismissed"]`, which counts as a refund
nowhere): asked again after another refund was recorded, before or after the
confirmation, it sends nothing until `confirmed_repeat:` (or take a new key).
The key of a request without one is the payment, what the ledger holds against it
and the amount, plus a count of the provider's refunds that figure does not see (by
hand with no payment named, or dismissed), so a later refund of the same size is a
new one. With none to count it is the key earlier releases made.
A failed Razorpay refund keeps its receipt, which the key makes: the same key is
answered `:refund_failed_use_new_key`, and a request without a key of its own gets
that too until the ledger changes (the dialog has a key per opening).
A refund that was made and would not go on the ledger is dismissed
(`dismiss_unrecorded_refund/2`, activity `billing.unrecorded_refund_dismissed`) and
kept in `metadata["refunds_dismissed"]`, read like a ledger row.
`refund_at_provider/3` sends nothing inside a caller's transaction
(`:in_transaction`).
The admin refund dialog takes this path for a provider method with a payment on
the invoice, unless "Already refunded at the provider — only record it" is ticked.
A refused refund gives the open dialog a new idempotency key; an unresolved one keeps it.
A refund that names no payment (recorded by hand) counts once, through
`paid_amount`, not against each payment (the webhooks' running-total
reconciliation still counts it against the charge). A refund the provider fails
later is put back by `reverse_failed_refund/2`: a reversal row (`"source" =>
"refund_failed"`), `reversed_by_uuid` on the refund row, the void it caused undone
(`metadata["voided_by_refund"]`, any of its refunds; the status follows the ledger),
`metadata["refund_failures"]` for the admin page,
an activity row written by the webhook processor (no LiveView is involved there);
a linked order stays refunded by design. On a running-total provider the processor
then reads the payment's refunded total back (optional provider callback
`refunded_total/1`: Stripe; EveryPay has it but reports no refund failures) and
books what the ledger lacks; a failed read-back fails the event for a redelivery.
A currency with more than two decimal places is refused for provider refunds and
new invoices (`:currency_too_precise`): the ledger columns are `numeric(15,2)`.
`metadata["void"]`, `["pay_link_generation"]`, `["voided_by_refund"]`,
`["refund_failures"]`, `["unbooked_payments"]`, `["payment_uncertain"]`,
`["payment_uncertain_lifted"]`, `["charge_keys_spent"]`, `["refund_pending"]` and
`["refunds_dismissed"]` are billing's
own: `Invoice.changeset/2` keeps them.

**Payments not booked, and charges that may have gone through.** A provider
payment in another currency than the invoice's, a second payment on a paid
invoice, and a payment for more than is left go to
`metadata["unbooked_payments"]` (`record_unbooked_payment/3`, its own transaction,
deduplicated by event and charge ids and the ledger), with an admin alert; the
webhook answers handled; an admin marks one dealt with
(`resolve_unbooked_payment/3`). A charge on a provider without idempotency keys
(everything but Stripe) that is neither a success nor a refusal sets
`metadata["payment_uncertain"]` and stops dunning for it; `confirm_no_payment_taken/1`
clears it and queues a retry, or, on a cancelled subscription's invoice, voids it. A
payment the webhook records for a cancelled subscription's invoice is also reported to
admins (`:subscription_ended`), to be refunded at the provider. A provider module that knows no money moved says so:
`{:error, {:not_charged, reason}}` when the payment call itself was refused
(Razorpay's 400 `BAD_REQUEST_ERROR`) — a refusal, so a first charge ends the
subscription as with any other provider — and
`{:error, {:charge_not_attempted, reason}}` when the charge never reached the card
(Razorpay's order creation failed), which is neither a refusal nor uncertain and goes
to dunning as usual. Dunning neither charges nor ends a subscription whose period
invoice carries an uncertain charge (no retry is queued; the admin's check queues
one) or a held payment (looked at again the next day). While a payment is held or a
charge is uncertain (`Invoice.payment_under_review?/1`, second payments excepted),
`create_checkout_session/3` refuses `:payment_under_review` and the pay pages show no
pay button.

**A Stripe charge with no clear answer** (`SubscriptionCharge`). Stripe saved-card
charges are marked before the request too, and the mark keeps the request
(`metadata["payment_uncertain"]["request"]`: key, amount, currency, card,
description, first send). The provider returns `{:error, {:outcome_unknown, _}}` for
a lost connection, a 5xx, a 409 and a payment with no final status. That request is
then repeated word for word under the same key, every hour (a dunning job) for 23
hours from the first send, by the daily run too when the job was lost or the process
died; no attempt is counted, the attempts cap and the grace period wait, and no alert
goes out. A repeat is settled only by an answer about the payment (success,
`requires_action`, a declined or expired card); Stripe switched off or a rejected
request leaves it waiting. A key Stripe holds for a request with other parameters
(`idempotency_error` other than a 409) goes to an admin at once
(`:idempotency_key_reused`). Otherwise an admin gets it (`:charge_interrupted`) after
23 hours, when the first send is dated more than five minutes ahead of the clock, or
when the request no longer fits (card changed or unusable, another amount due,
subscription cancelled, paused or set to cancel);
`confirm_no_payment_taken/1` then moves the next key on
(`metadata["charge_keys_spent"]`). The key of a first attempt is dated from the invoice,
not from this send: the release before may have used it and left no mark. While it waits the admin pages say so, the flag
cannot be cleared and the invoice cannot be voided (`:subscription_busy`).

**Set to cancel at the period end.** A charge pays for the period that starts at
`current_period_end` (at signup, the first one), so with `cancel_at_period_end`
nothing is sent or charged, whether or not that date has come: no repeat, no dunning,
no charge after an admin found no payment. A request with no answer goes to an admin,
dunning waits, one job a day, neither the cap nor the grace period ends the
subscription, and the daily run does on its date. Only the first send at signup
(`first_charge/1`) does not look at the flag.

**Guest invoices.** `create_guest_invoice/2` (no `user_uuid`, details in
`billing_details`); `InvoiceLinks` signs `Phoenix.Token`s over the invoice uuid with
the endpoint's `secret_key_base` (or `:invoice_link_secret`), 180 days by default
(`:invoice_link_max_age`). The token is the page's only credential and carries
the invoice's link generation (`metadata["pay_link_generation"]`), which
`revoke_invoice_pay_links/1` moves on to stop that invoice's links; a token of a
draft or of an invoice in the trash finds nothing. The page's `live_session` takes
core's `PhoenixKitWeb.CSP` session and on_mount.

**Reinstating a cancelled order.** `reinstate_order/3` (`reason`, `actor_uuid:`;
no actor when the system does it) takes a `cancelled` order back to
`metadata["cancelled_from"]` (`pending` when an old order has no trail),
clears `cancelled_at`, moves the revision on, enqueues the durable `:reinstated`
order event and broadcasts `:order_reinstated`. The trail is
`metadata["reinstated"]` (`status`, `reason`, `by_uuid`, `at`), billing's own like
`cancelled_from`; a reason is also appended to the stored `internal_notes` as
`Reinstated <date>: <reason>`. An invoice paid while the order was cancelled settles
it in the same transaction (confirmed, then paid, with `:order_confirmed` /
`:order_paid`). Paying and refunding read the linked order's
status under its row lock (step 7), so they wait for a reinstate in flight
instead of reading the order as cancelled. The reinstate decides on the locked row:
anything but `cancelled` is `:order_not_reinstatable` (`refunded` is final), an
order in the trash is `:order_trashed` - restore it first. The admin order page
offers *Reinstate order* under `manage_orders`.

**Giving an order to a user.** `assign_order_user/3` (`actor_uuid:`,
`actor_role:`, `metadata:` merged, a `nil` value removes the key) gives an order
without a user to one, whatever its status, with its userless invoices (void and
trashed ones too) and the userless ledger rows of the invoices that are now that
user's; a row naming the recording admin keeps it. Amounts, status and snapshot
stay; the revision moves once and `:order_updated` goes out; no durable event.
The user must be active and not `api_only` (`:user_not_assignable`; managed
organizations are fine). A repeat for the same user changes the order no more
but picks up what is still userless (an invoice moved onto the order, or created
for it without a user, afterwards). `create_invoice_from_order/2` gives its
invoice the stored order's user under the order lock, so a stale struct does not
leave it userless; the order edit form writes `user_uuid` only when the operator
changed it, for the same reason. There is no replace: another user's order is
`:already_assigned`. Also `:order_trashed`, `:user_not_found`, `:not_found`,
`:invoices_busy` (nothing written, call again). Locks: invoices by uuid, then
the order `FOR UPDATE`, so call it outside a transaction or in one holding no
counter and no order row - see "Lock order" in the `Migrations` moduledoc. The
admin order page offers *Assign to user* (core's `SearchPicker`) under
`manage_orders`.

**The trash.** `Order` and `Invoice` carry `trashed_at` / `trashed_by_uuid` (V8),
billing's own: `changeset/2` cannot set or clear them, only `trash_order/2`,
`restore_order/2`, `trash_invoice/2` and `restore_invoice/2` do. Trash is the only
"delete" the admin UI has; nothing purges it. Only a `draft` or `cancelled` order
without an open invoice (neither void nor in the trash) can be trashed, and only
a `draft` invoice that was never sent - an issued invoice is voided. The status
does not change, no email goes out, and the number stays used. A trashed order or
invoice refuses every change with `:order_trashed` / `:invoice_trashed`
(`get_order/2`, `get_invoice/2` and the lookups by number still find it);
`put_order_sync/2` still takes an external system's mark. Every listing, count and
the dashboard leave the trash out by default (`trashed: :only | :include`
brings it back), and so do a customer's orders, the invoices preloaded on them
and `get_order_by_uuid/2`. An invoice cannot be created for, moved onto or
restored onto an order in the trash (`:order_trashed`). A restore is also refused
for a cancelled order (`:order_cancelled`; an invoice trashed from it stays in the
trash until the order is reinstated, and its number stays used) and for an order
with another invoice that is neither void nor in the trash
(`:order_has_open_invoices`); creating an invoice for a cancelled order is as it
was before the trash. The checks lock the order row against `trash_order/2`. A stored order is edited only while its stored status is `draft`
or `pending`: `update_order/2` re-checks that, and any status change, on the
locked row, so a stale struct cannot undo a cancellation. Its total and currency
cannot change while it has an invoice that is neither void nor in the trash
(`:order_amount_invoiced`): a settled invoice settles its order, so the order would
be paid for an amount nobody billed. `:invoice_out_of_date` stays for rows older than
that rule. `mark_order_paid/2` records no payment, so it refuses an order with a
draft, sent or overdue invoice outside the trash (`:order_has_open_invoices`), which
could still be paid: `mark_invoice_paid/2` settles such an order. It takes a paid
invoice, as that is how an order its invoice failed to move is put right. Trashing and
restoring do not touch `updated_at`, but move an order's revision (`trashed_at` is a
revision field), so an external system that holds the order takes it again (an ERP marks
it for deletion). An optional `:reason` passed to `trash_order/2` is appended to the
stored `internal_notes` as `Trashed <date>: <reason>`. A void invoice of an order in the
trash stays in the invoice lists: it is an issued document, and only a draft can be
trashed.
`OrderPayment.start_order_payment/2` refuses an order in the trash (`:order_trashed`)
and skips an invoice of it that is in the trash, making a new one.

### Contexts and services

- **`PhoenixKitBilling`** — system config, and CRUD plus lifecycle for orders,
  invoices, transactions, subscriptions, billing profiles and currencies.
- **`Events`** — PubSub broadcasts for LiveView updates.
- **`Providers`** — registry (`:stripe`, `:paypal`, `:razorpay`, `:everypay`),
  availability checks, routing to the right implementation. PayPal offers no hosted
  checkout yet (`hosted_checkout?/1`, `list_checkout_providers/0`): its approved
  orders are never captured and its webhooks need the whole header map, so it is
  left out of pay buttons and `create_checkout_session/3` refuses it.
- **`Utils.WebhookProcessor`** — normalizes provider webhooks into transactions
  and status updates.
- **`Workers.SubscriptionCharge`** — what signup and the renewal and dunning workers
  share. A period has one invoice, found by `subscription_uuid` and
  `metadata["period_end"]`, which also records the billing length the period moves
  by (`metadata["interval"]`, `["interval_count"]`), committed before the provider call so no counter waits on
  a charge and a retry finds it. A period paid some other way is not charged again,
  nor is one whose invoice a full refund voided (`metadata["voided_by_refund"]`, no
  other invoice of the period standing): the subscription moves on without a charge,
  unless it is set to cancel. A card is asked only under the run's own mark: an
  invoice claimed without one (closed by a full refund, under a flag) that has become
  chargeable by the second transaction (the refund failed, the flag was lifted by
  `checkout.expired` or "no payment was taken") is left to the next run (`:skipped`),
  which marks it before the charge.
  With no plan to move the period by, a refunded one is dunned like any other, so the
  attempts cap and the grace period end it; a paid one is not ended over that. A
  decline is a handled outcome, never `{:error, _}` from `perform/1`: Oban would
  retry it within seconds and use up the dunning attempts. A charge the ledger refused
  (`:charged_not_recorded`) is not retried at all.
- **A subscription pays in advance, at the price it stored, with the tax inside it.**
  `create_subscription/2` charges a plan with no trial on the spot, so it needs a
  `:payment_method_uuid` and refuses to run in a transaction (`:in_transaction`). It
  inserts the row `active` with a period of no length, which the payment ends: a crash
  there leaves it due, and the daily run retries it on the same invoice. A decline
  cancels the row and voids the invoice, and the reason is returned. A trial's period
  is the trial, charged once it is over; the daily run leaves trials alone until then,
  and takes other subscriptions up to 24 hours early. A free plan moves on with no
  invoice and no provider call. Renewals bill `subscription.price`,
  `subscription.currency` and `subscription.plan_name`, never the plan's:
  `change_subscription_type/3` and `apply_plan_price/1` are what move them, and both
  leave an invoice already made alone. The billing interval is not stored on the
  subscription, so `update_subscription_type/2` refuses to change it while a
  subscription that is not cancelled is on the type. The invoice shows the net and the tax at
  `tax_rate_for/1`: the standard rate of the billing profile's country, or the default
  rate without a profile, and none while tax is off. An order adds its tax on top; a
  plan's is inside the price.
- **`InvoiceEvents` and `OrderEvents`** — durable hooks for other modules: one Oban
  job per (event, handler), enqueued in the transaction that changed the record,
  delivered at least once with the record re-read. A handler is found through
  `billing_invoice_event_handlers/0` or `billing_order_event_handlers/0`, or the
  `:invoice_event_handlers` and `:order_event_handlers` config, and is not handed
  `event_uuid`, and (order uuid, event) is not one occurrence - an order cancelled,
  reinstated and cancelled again fires `:cancelled` twice - so a handler's effect is
  idempotent against the order's status. An order's `:refunded` takes a full refund.
  A handler ends with a catch-all clause: events are added over time
  (`:reinstated` was), and one with no clause fails its job. PubSub still goes out
  after the commit.
- **`EmailDefaults`** — the fallback copy for the four financial emails, handed
  to `PhoenixKit.Mailer.send_from_template/4` as `:defaults`. Resolution order is
  an active database template, then a host override file for the recipient's
  locale, then this — so billing owns its own copy rather than depending on
  `phoenix_kit_emails` seeding it. Each email is a `subject`, a `markdown` body
  (the HTML version: a button to the document, the line items as
  `{{{line_items_table_html}}}`, which billing builds escaped and styled inline)
  and a `text` body (`{{line_items_text}}`). `PhoenixKitBilling.email_send_opts/4`
  is everything a send passes: the defaults, `layout: "billing"` and the
  customer's `locale:`. `catalog_entries/0` feeds core's email preview through
  `email_templates/0`. `line_items_html` stays bare `<tr>` rows — database
  templates and exported `html.html` files wrap it in their own table.
- **`Notifications`** — resolves the admin audience as the union of permission
  holders, Owner-role holders and `"*"` superadmins (the first alone misses the
  primary operator of a default install). Notification copy carries a document
  number and an amount, never customer PII. Every send is wrapped: a notification
  reports a committed fact and must never be able to undo it.

### Currency cache

`children/0` starts a `PhoenixKit.Cache` named `:billing_currencies` (5-minute
TTL), picked up automatically by `PhoenixKit.Supervisor` — no host wiring.
`Currency.present/3` makes up to three currency queries per call and a catalogue
page renders dozens of prices; the cache makes that O(1) after the first miss.
`get_base_currency/0` and `get_currency_by_code/1` read it,
`invalidate_currency_cache/0` clears it and then issues a `Cache.stats/1` call as
a barrier, so a subscriber reacting to `{:currencies_changed, code}` cannot
observe a stale entry.

### PubSub topics

`phoenix_kit:billing:orders`, `:invoices`, `:profiles`, `:transactions`,
`:credit_notes`, `:subscriptions`, `:currencies`. Every topic also supports a
per-user form with a `:user:<user_uuid>` suffix (nothing is sent there for a record
without a user). One invoice's events, and its transactions', also go to
`phoenix_kit:billing:invoices:invoice:<uuid>` (`Events.subscribe_invoice/1`).

A subscription's change of period or status goes out through
`Events.broadcast_subscription_change/2`, which compares the row before and after the
write: `:subscription_renewed` when the period ends later, `:subscription_status_changed`
when the status is another (a cancellation now sends it beside `:subscription_cancelled`).
It sends nothing inside a transaction and never raises. `SubscriptionCharge` notes what
its transaction wrote and announces it once that one is committed; code that writes a
subscription's status or period anywhere else calls it after the commit. A sign-up is
`:subscription_created` alone, unless its payment was confirmed late (`Events` moduledoc).

Trashing announces `{:order_trashed, order}` / `{:order_restored, order}` and
`{:invoice_trashed, invoice}` / `{:invoice_restored, invoice}` on the order and
invoice topics - and nothing else with them: not `:order_updated`, `:order_cancelled`
or `:invoice_voided`, and no durable `InvoiceEvents` or `OrderEvents` event.
Reinstating announces `{:order_reinstated, order}`; unlike trashing it does enqueue a
durable `OrderEvents` `:reinstated` event. A subscriber with a strict `handle_info/2`
needs a catch-all clause for these.

### Permissions

Base key `"billing"` reaches the billing Dashboard (sections filtered by
sub-key) and nothing else. Sub-permissions (core enforces
sub-implies-base): `manage_orders`, `manage_invoices`, `manage_subscriptions`,
`manage_settings`; each gates both reading and changing its records (orders,
transactions and billing profiles; invoices and their documents; subscriptions
and types; currencies, providers and settings). The split follows what an operator would actually delegate —
chasing invoices is not rotating provider API keys, and neither is refunding an
order.

⚠️ Core auto-grants a **new** sub-permission to the Admin system role only, so a
custom role holding base `"billing"` keeps its reads and loses mutations until an
operator re-grants. Secure by default, but a breaking authorization change for
that host — say so when adding one.

### Settings keys

All stored through `PhoenixKit.Settings` under module `"billing"`, prefix
`billing_`:

- System: `billing_enabled`, `billing_tax_enabled`, `billing_default_tax_rate`,
  `billing_invoice_due_days`, `billing_payment_terms`, `billing_snapshot_policy`.
- Numbering prefixes: `billing_invoice_prefix` (`INV`), `billing_order_prefix`
  (`ORD`), `billing_receipt_prefix` (`RCP`), `billing_credit_note_prefix`,
  `billing_payment_confirmation_prefix`, `billing_transaction_prefix`.
- Company and bank: `billing_company_name`, `billing_company_country`,
  `billing_bank_account_holder` (company and bank details for invoice headers also
  come from core's `PhoenixKitWeb.Live.Settings.Organization`).
- Printed documents (`DocumentBranding`): `billing_document_logo_file_uuid` (a
  media-library file; unset falls back to core's `auth_logo_file_uuid`, then the
  company name) and `billing_document_footer` (free text closing every printable
  document and every financial email; at most 1000 characters, core's limit for
  a setting value). The settings page saves both in one transaction.
- Subscriptions: `billing_subscription_grace_days`, `billing_dunning_max_attempts`.
- Per provider: `billing_<provider>_enabled`, `_mode`, plus that provider's
  credential keys (`billing_stripe_secret_key`, `billing_paypal_client_id`,
  `billing_razorpay_key_id`, `billing_everypay_api_username`, …) and webhook
  secrets; `billing_everypay_account_currency` (optional, not a credential: blank =
  unknown) is the EveryPay account's currency.

The base currency is the `is_default` row in `phoenix_kit_currencies`, not a
setting.

### Core compatibility

`mix.exs` requires `phoenix_kit >= 3.15.0 and < 4.0.0` — every core from 3.15.0
through 3.x and nothing else. 3.15.0 is the core this package is built and tested
against; billing calls its `PhoenixKitWeb.CSP` unguarded. Core 3.x
does not create this module's tables; this module's own chain builds them.
Adopting a newer core API means raising the floor in the same commit.
`test/core_pin_conformance_test.exs` guards the requirement in both directions:
it fails if the pin is re-narrowed to a single minor (a three-segment `~> 3.15.0`
admits no 3.16), if it re-admits a core below the floor, or if a local
`path:` override reaches a commit.

That covers *which* core resolves, not whether it still exports what this package
calls. `PhoenixKitBilling.CoreCompat` declares that surface in four lists —
unguarded `runtime_calls/0`, `optional_calls/0` already behind
`Code.ensure_loaded?/1`, `compile_time_modules/0` that are `use`d or `import`ed,
and `sibling_calls/0` owned by another package — and:

- `test/phoenix_kit_billing/core_api_contract_test.exs` fails with the missing
  functions named, so `mix test` after a core bump reports exactly what moved. One
  test re-derives the call list from billing's own AST, so a new call site nobody
  declared fails the suite instead of escaping the inventory.
- `Supervisor.init/1` logs the same report at boot: `:error` when unguarded calls
  are missing, `:warning` when only guarded ones are.

It does not cover semantics. A core that keeps `Settings.get_setting/2` and
changes its return shape passes every check here; only running the suite against
that core catches it (`PHOENIX_KIT_PATH`, above).

### Host integration

⚠️ **Webhook signature verification requires the host to wire
`PhoenixKitBilling.Plugs.CacheBodyReader` into `Plug.Parsers`.** Provider
webhooks verify signatures against the **raw** request body, so the host endpoint
must pass `body_reader: {PhoenixKitBilling.Plugs.CacheBodyReader, :read_body, []}`.
`mix phoenix_kit_billing.install` wires it automatically. Without it every webhook
returns `400` with `:no_raw_body` before any processing: the default parser has
already consumed the body and the signature check cannot run.

Exercising the Stripe webhook path on localhost (test keys, `stripe listen`, the
`whsec_…` secret, `stripe trigger`) is written up under "Testing Stripe locally"
in `README.md`.

## Database & migrations

Owns a versioned chain: `PhoenixKitBilling.Migrations` via `migration_module/0`,
marker `pkb_schema:<N>` as a `COMMENT ON TABLE
phoenix_kit_payment_provider_configs`, currently **V8**. A marker-less table reads
as version 0 (the core-baseline shape). `mix phoenix_kit.update` applies the chain
in hosts; the test suite applies it by executing
`Migrations.up_statements/2` as data (see Testing).

- **V1 adopts, it does not change.** `phoenix_kit_payment_provider_configs` is a
  core V135 baseline table; V1 runs a shape-identical `CREATE TABLE IF NOT EXISTS`
  with core's own index and constraint names and stamps the marker. From then on
  this chain owns the table's future shape. Because V1 changes nothing, core's
  `ExpectedSchema` manifest (which still audits the V135 shape) stays accurate and
  no core release is required. Never edit V1 — a shape change is V2+.
- **V2 shapes `phoenix_kit_currencies`** (also core-created): a partial unique
  index `phoenix_kit_currencies_default_uidx` on `(is_default) WHERE is_default`,
  plus `rounding_rule` (`varchar(16) NOT NULL DEFAULT 'exact'`) and
  `rate_updated_at`. Uniqueness of the default currency was held only by the
  transaction in `set_default_currency/1`; two `is_default` rows make
  `get_default_currency/0` raise `Ecto.MultipleResultsError`. A host can already be
  in that state, so V2 demotes every default but one (lowest `sort_order`, then
  oldest) immediately before creating the index — otherwise `CREATE UNIQUE INDEX`
  aborts the chain on exactly the databases that need it. That `UPDATE` is the only
  row-level write this chain makes to a core-created table, and it only repairs a
  state no reader can handle.
- **V3 adds `phoenix_kit_orders`' frozen-currency columns** — `base_currency`,
  `exchange_rate`, `base_total`, nullable, with the exact names and types core's
  own eventual migration uses, so that release's `ADD COLUMN IF NOT EXISTS` no-ops
  and its backfill still does the work. V3 deliberately backfills nothing:
  inventing a derivation here would duplicate — and risk disagreeing with — logic
  that belongs to whichever release owns getting it right. Every reader treats
  `nil` as "unknown".
- **V4 adopts the remaining core-baseline billing tables** (no shape change).
- **V6 closes V4's ordering gap**: V2 and V3 alter `phoenix_kit_currencies` and
  `phoenix_kit_orders`, which V4 creates, so on a database without core's copy
  V2 failed first. V6 emits those two tables' base `CREATE TABLE IF NOT EXISTS`
  (shared with V4) **between V1 and V2**, and carries core's seed rows (EUR
  default/GBP/USD currencies; bank_transfer/cod/paypal/stripe payment options)
  inside the `DO` block that creates the table — so they appear only on a
  database this chain builds and never over a host's own rows (re-seeding with
  `ON CONFLICT DO NOTHING` would restore deleted ones, and EUR as default would
  collide with V2's unique index). V6's tables are not gated on `target >= 6`:
  each comes with the first version that needs it (currencies from 2, orders
  from 3, payment options from 4), so a host's migration file pinned below 6
  still builds on a database where core created none of these (core 3.x). Core
  2.x still creates all of these first; since V6 this chain builds them alone
  (`test/phoenix_kit_billing/integration/migrations_build_alone_test.exs`, seeds in
  `migrations_adoption_test.exs`). A shape change is a new version here, never a
  core migration. The email templates core seeds for billing are not carried:
  `EmailDefaults` is billing's own fallback.
- **V7 adds the number counter**: `phoenix_kit_billing_number_sequences`, the
  one table this chain creates itself (core never had it). Order, invoice,
  receipt and transaction numbers come from it, taken in the transaction that inserts the row
  using the number (`next_number/2` in `PhoenixKitBilling`); the old
  `count(rows of the year) + 1` handed out a taken number once a row was
  deleted. A generated number that a row already has is skipped (a savepoint,
  after lifting the counter to the highest number of the year's rows or, for
  invoices, to the end of the unbroken run that starts at that number or at the
  taken one, whichever is higher; up to 20 tries).
  `down/1` below V7 drops the table. A create holds its counter row
  until its transaction ends; the lock order (counters, invoice rows and the order
  rows the trash and the invoice guards take) and the rules for calling a create
  inside your own transaction are in the "Lock order" section of the `Migrations`
  moduledoc and the `@doc`s.
- **V8 adds the trash**: `trashed_at` and `trashed_by_uuid` (no foreign key) on
  `phoenix_kit_orders` and `phoenix_kit_invoices`, plus a partial index per table
  over the rows that are in the trash and, on invoices only, one over the rows
  that are not (orders already have `phoenix_kit_orders_inserted_at_idx` on
  `inserted_at`, so a partial twin would only add write cost). `down/1` below V8
  drops the four columns and the indexes - never a table - so what was in the
  trash reads as not trashed again.
- **V5 lets a payer be a billing email instead of an account**:
  `phoenix_kit_invoices.user_uuid` and `phoenix_kit_transactions.user_uuid`
  drop `NOT NULL`, and `phoenix_kit_invoices_payer_check` requires a user or a
  non-blank `billing_details->>'email'`. `down/1` below V5 raises while guest
  rows exist rather than deleting or re-attributing money records.
- **One chain version per release, not one per column.** Related changes ride in
  the same version.
- **`down/1` never drops a core-created table.** It unstamps the marker and reverses the
  objects a version added (V3's columns, V2's index and columns). The tables are
  core-created; only core's own baseline rollback may drop them (V7's counter table,
  which this chain created, is the one `down/1` drops; V8's columns and indexes on
  core's orders and invoices tables are dropped, the tables never).
- A version that changes the shape of a core-created table can put core's
  `ExpectedSchema` manifest out of date — coordinate before adding one, do not
  assume silence means agreement. Core's own chain no longer touches module
  tables (since V223), so a change belongs here.
- The schema prefix is validated against `^[a-zA-Z_][a-zA-Z0-9_]*$` before it
  reaches interpolated DDL, and an invalid prefix must surface as the
  `ArgumentError`, never be swallowed into version 0.

All schemas `use PhoenixKit.SchemaPrefix` and use UUIDv7 primary keys, except
`NumberSequence`, which is keyed by (scope, year); migrations generate uuids with
`uuid_generate_v7()`, never `gen_random_uuid()`.

## Testing

Test database `phoenix_kit_billing_test`. Unit tests (schemas, changesets, pure
functions, the migration-statement parsers, the pin and pot guards) always run.
DB-backed tests are tagged `:integration` through `PhoenixKitBilling.DataCase` and
are excluded automatically when the database is absent or unreachable — the helper
makes one classified connection attempt with the repo's own credentials and
transport (core's `PhoenixKit.TestSupport.PostgresPreflight`) and prints the
reason when it fails.

`test/test_helper.exs`:

- `Code.require_file/2`s each `test/support` module explicitly. Elixir 1.19's
  `mix test` no longer auto-loads modules from `:elixirc_paths` test directories at
  test-helper time.
- Builds the schema with `PhoenixKit.Migration.ensure_current/2` (the call a host
  makes in production), then applies this module's chain on top by executing
  `PhoenixKitBilling.Migrations.up_statements/2` as data — `up/1` would need an
  `Ecto.Migrator` runner. **Both halves are required:** from V2 on, `Currency`
  declares columns only this chain creates, so core's baseline alone makes every
  currency insert raise `undefined_column`.
- Starts the pieces the host supervisor would: `PhoenixKit.PubSub.Manager`,
  `PhoenixKit.Cache.Registry` then the `:billing_currencies` cache (in that order —
  without it the currency getters degrade to a silent permanent cache miss and the
  query-count test measures the uncached number), `PhoenixKit.ModuleRegistry` with
  `PhoenixKitBilling` registered (without it every `Scope.can?/2` answers false and
  the authorization tests pass for the wrong reason), and
  `PhoenixKit.Users.RateLimiter.Backend` (registration flows crash without its ETS
  table).
- Forces `PhoenixKit.Config`'s URL prefix to `/` in `:persistent_term`, so the test
  router matches admin paths at `/en/admin/billing/...`.
- Starts `PhoenixKitBilling.Test.Endpoint` (with `server: false`) only when the
  database is available.

Support modules under `test/support/`: `DataCase` (Ecto SQL sandbox),
`LiveCase` (LiveView cases wired to the test `Endpoint` + `Router`), `Test.Repo`,
`Test.Endpoint`, `Test.Router`, `Test.Layouts`, `Test.Hooks` (the test endpoint
does not load core's hooks, so this replicates what `live_session
:phoenix_kit_admin` does in production: populating
`@phoenix_kit_current_scope` and `@phoenix_kit_current_user` from the test
session), `ActivityLogAssertions`. Test-only deps: `lazy_html` for HTML assertions;
`.dialyzer_ignore.exs` filters known third-party warnings. `mix test.setup` creates
the test repo, `mix test.reset` drops and recreates it.


## Feature notes

| Feature | Constraint | Notes |
|---|---|---|
| Agentic Commerce payment leg | The payment leg maps onto the existing `Providers.Provider` behaviour and the Stripe provider (`charge_payment_method` plus webhook idempotency) — a watch-item, nothing is built. The feed and checkout endpoints belong to ecommerce or a bridge plugin, not here. | `dev_docs/agentic_commerce_payments.md` |

## Versioning & releases

SemVer. The version is single-sourced in `mix.exs` (`@version`); `version/0`
reads it at compile time and the behaviour test asserts against
`Mix.Project.config()[:version]`, so nothing else needs bumping.

Release procedure (the steps the maintainer runs):

1. Bump `@version` in `mix.exs`; add a `CHANGELOG.md` entry headed `## x.y.z - YYYY-MM-DD`.
2. `mix precommit` clean.
3. Commit (`"Bump version to x.y.z"`) and push; verify the push landed.
4. `mix hex.publish`.
5. Tag, matching the form of the newest existing tag (`git tag --sort=-creatordate | head -1` shows it), and push the tag.
6. GitHub release via `gh release create` if the repo does those (`gh release list` shows whether it does).

Tags are immutable pointers: never tag before the commit is pushed and the
publish has succeeded.

## Pull requests & commits

- Commit messages start with an action verb (`Add`, `Update`, `Fix`, `Remove`, `Merge`).
- Version bumps and CHANGELOG entries land with the release commit on upstream, not in feature PRs.
- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

## TODOs

- **Compat shim removal.** Delete `lib/phoenix_kit_billing/compat/billing.ex` and
  the `elixirc_options: [ignore_module_conflict: true]` line in `mix.exs` once core
  no longer ships the `PhoenixKit.Modules.Billing` namespace. The option exists only
  to tolerate that deliberate redefinition.
- **Component migration tail.** Subscription-type, billing-profile and order forms
  use core `<.input>/<.select>/<.textarea>`. Still raw HTML by design: the order
  form's customer and billing-profile dynamic selects and per-row line-item inputs
  (custom `phx-` handling, no changeset backing), checkbox and radio groups with
  bespoke daisyUI layouts, and the filter/action selects on list pages. Migrate one
  when it gains changeset backing.
