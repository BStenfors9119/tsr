# Client Delinquency & Dunning Emails — Analysis

**Status:** Analysis / design draft (not built)
**Date:** 2026-06-24 (revised same day after code verification)
**Scope:** admin (Clients view) + backend (Stripe, MySQL, email). Cross-cutting → lives here.

> **Revision note (2026-06-24):** verified the data model against `_db/tsr_schema.sql`. **Both
> `client_billing_locations` (line 135) and `billing_emails` (line 56) exist** — the original draft
> was right about that. (An interim edit wrongly claimed they didn't; that's been undone.) §3 below
> reflects the real **hybrid** model: `client.stripe_id` = org-level Stripe Customer **plus** a
> `client_billing_locations(client_id, location_id, stripe_id)` row per billed location, surfaced by
> `getClients()` / `getAllClients()`. What's genuinely new/confirmed this pass: (a) the front-end
> send paths hit the wrong (`/api`, not `/api/billing`) URLs and are dead today; (b) the past-due
> route does **not** log to `billing_emails` — that table is currently unused; (c) `makeRequireAuth`
> is at `auth.routes.js:84`. Goal-1 tier is **"Late Notice"** (carries the 10% late-fee rule).

## 1. Goal

From the Clients view, an operator should be able to:

1. **See which clients are delinquent** — at a glance, and filter the list to just them.
2. **See *which location(s)* are delinquent** for a given client (billing is per-location, see §3).
3. **Send one of three tiered dunning emails, scoped to a specific client location**, naming the
   delinquent location(s):
   - **Late Notice** — "payment is past due; a late fee now applies." (carries the existing 10%
     late-fee rule from `overdue-email.js`).
   - **Suspension Warning** — "pay by X or service will be suspended."
   - **Account Suspended** — "service for these locations has been suspended."

   Each notice is **per client location** — the operator picks the location(s) on a client card and
   the email names them. The mechanism that makes this possible is the Stripe
   `subscription.metadata.location_id` tag described in §3.

Payment system of record is **Stripe**. Everything below is shaped by how TSR's data already
maps onto Stripe.

---

## 2. What already exists (don't rebuild)

The good news: a surprising amount of the plumbing is already here. This is more "connect +
formalize" than "build from scratch."

### Admin (Lit + Shoelace, `dev/tsr/admin`)

| File | What it does today |
| --- | --- |
| `src/clients/clients-page.js` | The Clients view. Grid of client cards; fetches `GET /api/clients` + `GET /api/locations`, joins them client-side via `location.client_id === client.id`. Already has a **filter panel** (search / status / sort) and renders a per-client **billing status** indicator and location count. Drill-down to a location via `location-selected` event. |
| `src/billing/client-billing.js` | Per-client subscription/invoice panel. Calls `GET /api/billing/subscriptions/{stripeId}` and `GET /api/billing/invoice/{invoiceId}`. Already understands Stripe states: `active`, `past_due`, `canceled`, `unpaid`; invoice `paid`/`open`/`uncollectible`. Computes an "overdue / pending / paid" rollup. |
| `src/billing/stripe-billing.js` | Location-level billing management. Has a **"Send Past-Due Statement"** button → `POST /api/statement/send/past-due/{customerId}`, plus a "Send Billing Email" itemized-email dialog. Knows "Location-Specific vs Client-Level" billing. |
| `src/billing/overdue-email.js` | Overdue-notice composer. Already encodes business rules: **overdue only if >3 days past due** (`isOverdueByMoreThan3Days`) and a **10% late fee** (`calculateOverdueAmount`). Customizable subject/body. |

So the Clients view *already surfaces billing status* and *already has overdue-email UI* — just
not organized around the three-tier dunning workflow, and not driven by a real delinquency
signal.

### Backend (Node/Express, `dev/tsr/backend`)

- **Stripe SDK** `^8.29.0`, initialized in `app/billing/billing.routes.js:5` and
  `app/clients/client.routes.js:7`. ⚠️ **Live secret key is hardcoded in source** (and test key
  switched by `NODE_ENV`). Must be fixed before shipping anything that touches more billing.
- **Stripe ops implemented:** `subscriptions.list/create/update/del`, `invoices.list/retrieve`,
  `customers.create`. No charges/checkout/payment-intents.
- **Existing dunning route:** `POST /api/billing/statement/send/past-due/:customerId`
  (`billing.routes.js:120`). Reads an HTML template from
  `email-templates/past-due/{customerId}.html` (per-customer files exist today: `17.html`,
  `20.html`) and sends via nodemailer/Gmail. ⚠️ **It does NOT log the send** — the handler never
  touches `sqlConn`. The **`billing_emails` table exists** (`tsr_schema.sql:56`:
  `id, client_id, addresses, sent, opened, ts`) but **nothing writes to it** — no proc, and this
  route bypasses it. So there's an audit table, just an unused one.
- ⚠️ **Front-end send paths are broken against the live backend.** `stripe-billing.js` and
  `overdue-email.js` call `/api/subscriptions`, `/api/invoices/:id`,
  `/api/statement/send/past-due/:id`, and `/api/send-email` — all **missing the `/billing` prefix**
  (or, for `/send-email`, nonexistent). The real routes are all under `/api/billing/*`. These must
  be fixed regardless of the dunning work.
- **Email:** nodemailer `^6.2.1` → Gmail SMTP as `admin@SodaPopSystems.com`. ⚠️ **Credentials
  hardcoded** in `billing.routes.js` and `tsr/tsr.routes.js`. No env vars.
- **No Stripe webhooks at all.** Nothing listens for `invoice.payment_failed` or
  `customer.subscription.updated`. Delinquency is therefore *not* being detected automatically
  today.
- The notifier submodule is **FCM-only** — no email there. Don't route dunning through it.

---

## 3. The one fact that shapes everything: the billing model (verified)

Billing is a **hybrid**: an org-level Stripe Customer on the `client` row, **plus** a per-location
billing row in `client_billing_locations`. Verified against `_db/tsr_schema.sql` and the procs.

```
client (1) ──< client_billing_locations >── (1) location
  │ stripe_id (varchar45)     │ client_id, location_id, stripe_id (varchar100)
  ▼                           ▼
Stripe Customer           per-location Stripe id  ──► that venue's subscriptions/invoices
(org / client-level)      (used as a Customer id by client-billing.js)
```

- **`client.stripe_id`** (`tsr_schema.sql:121`, varchar 45) — set by `stripe.customers.create(...)`
  in `client.routes.js` POST `/clients`, persisted via `saveClient(...)`. The **org-level Stripe
  Customer**, one per client.
- **`client_billing_locations`** (`tsr_schema.sql:135`) — `(id, client_id, location_id, stripe_id
  varchar 100)`. The **per-location billing link**. `getClients()` / `getAllClients()`
  (`tsr_schema.sql:3526` / `3090`) `LEFT OUTER JOIN` it and `SELECT c.*, cbl.stripe_id`.
- ⚠️ **Column-name collision in `getClients`:** the result has two `stripe_id` columns (`c.stripe_id`
  and `cbl.stripe_id`); the joined one wins in the JSON object. So `/api/clients`'s `stripe_id` is
  the **per-location** id when a `cbl` row exists, and **NULL** (LEFT JOIN) when it doesn't —
  silently shadowing the org-level `client.stripe_id`. And a client with several billed locations
  returns **multiple rows**, which the front-end dedups by `client.id` keeping the first
  (`clients-page.js:649`) — so only the first location's billing id survives. This is the messy
  reality the dunning UI has to work around.
- `client-billing.js` passes that `stripe_id` to `/api/billing/subscriptions/{id}` →
  `subscriptions.list({ customer: id })`, i.e. it's **used as a Stripe Customer id**. (Confirm
  whether each `cbl.stripe_id` is a distinct per-location Customer vs a Subscription — usage says
  Customer; **verify against live Stripe data**.)
- There is **also** a parallel Stripe-side tag, `subscription.metadata.location_id` /
  `invoice.metadata.location_id`, which `stripe-billing.js:308-333` filters on. Use it to attribute
  individual subs/invoices to a venue *within* a customer.
- ⚠️ `location.stripe_customer_id` does **not** exist as a column (no schema/backend reference);
  `stripe-billing.js:268`'s check on it is a **dead branch**. The real per-location link is
  `client_billing_locations`.

**Implication for "which location is delinquent":** enumerate a client's
`client_billing_locations` rows → for each `(location_id, stripe_id)` pull subscriptions + latest
invoice → compute `{ daysPastDue, tier }`. A client is delinquent iff ≥1 of its locations is
past-due, and we can name the exact venue via `location_id`. This is what makes the **per-location**
email goal achievable — **but** the `getClients` collision/dedup above means the existing
`/api/clients` payload can't be trusted to carry every location's billing id; the delinquency read
(§5) should query `client_billing_locations` directly, not lean on the deduped clients list.

⚠️ **Data-completeness risk:** per-location naming only works for locations that have a
`client_billing_locations` row (and, secondarily, subs tagged with `metadata.location_id`).
Auditing coverage of `client_billing_locations` vs. actually-billed locations is a prerequisite
(see Open Questions).

---

## 4. Defining "delinquent" (the core business logic)

Stripe is the source of truth. For each location's subscription we can read:

- `subscription.status` — `past_due`, `unpaid`, `canceled`, `active`, …
- `subscription.latest_invoice` → invoice `status` (`open`/`paid`/`uncollectible`) and
  `due_date` / `created`.

**Proposed delinquency = the subscription's latest invoice is `open` and past its due date**, with
**days-past-due** driving the tier. This reuses the rule already in `overdue-email.js` (>3 days).

### Tier thresholds (defaults — confirm with Bryan)

| Tier | Trigger (days past due) | Email | Side effect |
| --- | --- | --- | --- |
| **Current** | invoice paid / not yet due | — | — |
| **Late Notice** | 1–14 days | "Late Notice" (states the 10% late fee) | none |
| **Suspension Warning** | 15–29 days | "Suspension Warning" | none (states a suspend-by date) |
| **Account Suspended** | 30+ days | "Account Suspended" | optionally suspend service |

These are starting numbers. They should be **config**, not hardcoded. Note the existing 3-day /
10% late-fee rule in `overdue-email.js` — decide whether the late fee stays and where it sits in
the tiers.

**Open question — does "Account Suspended" *do* anything?** Sending the email is easy. Actually
suspending a venue's TSR service (disabling receivers / the location) is a separate, riskier
action. Recommend **phase 1 = email only** (the email *states* the account is suspended), and treat
real service-suspension as a later, deliberately-gated phase.

---

## 5. How to detect delinquency: two options

### Option A — On-demand Stripe query (recommended for phase 1)

A new backend endpoint computes delinquency live from Stripe when the Clients view loads.

- `GET /api/billing/delinquency` → for every client, **enumerate its `client_billing_locations`
  rows** `(location_id, stripe_id)`, pull each one's subscriptions + latest invoice, compute
  `{ daysPastDue, tier }` per location, and roll up to a per-client status (worst tier wins). Where a
  customer has several subs, disambiguate by `subscription.metadata.location_id`. Query
  `client_billing_locations` directly — don't rely on the deduped `/api/clients` payload (§3).
- **Pros:** no webhooks, no new sync state, always accurate, matches the existing "query Stripe
  live" pattern in `client-billing.js`. Ships fast.
- **Cons:** N Stripe calls per page load. Mitigate by iterating subscriptions per customer (already
  how `client-billing.js` works) and **caching** the result for a few minutes. With ~dozens of
  clients this is fine; revisit if the fleet grows large.

### Option B — Webhook-driven status column (phase 2 / scale)

Add a real Stripe webhook (`POST /api/billing/webhook`) for `invoice.payment_failed`,
`invoice.paid`, `customer.subscription.updated`; persist a `payment_status` + `days_delinquent` on
the location/subscription; the Clients view reads cached DB state.

- **Pros:** no per-load Stripe fan-out; enables scheduled auto-dunning later.
- **Cons:** more moving parts — webhook signature verification, an unauthenticated-by-design route
  (Stripe's servers call it), reconciliation/backfill, a new status column to keep correct.

**Recommendation:** Build **A** now (it directly delivers the three goals), structure the backend
so the per-location tier computation is a shared function, then layer **B** on top later for scale
and automation without changing the UI contract.

---

## 6. Sending the dunning email

Extend the existing send route rather than inventing a new path.

### Templates: switch from per-customer to per-tier

Today templates are `email-templates/past-due/{customerId}.html` — one file per client (only
`17.html` / `20.html` exist), which doesn't scale and can't express tiers. Replace with **per-tier
templates with token substitution**:

```
email-templates/dunning/late-notice.html
email-templates/dunning/suspension-warning.html
email-templates/dunning/account-suspended.html
```

Tokens filled at send time: `{{clientName}}`, `{{locationsTable}}` (the delinquent locations with
amounts/days/invoice links), `{{totalDue}}`, `{{suspendByDate}}`, `{{payLink}}`. The
`{{locationsTable}}` is what satisfies "specify the location(s) that is delinquent."

### Endpoint

`POST /api/billing/dunning/send` body:

```jsonc
{
  "clientId": 17,
  "tier": "late-notice" | "suspension-warning" | "account-suspended",
  "locationIds": [42, 57],     // the delinquent locations to name in the email
  "emailTo": ["owner@bar.com"], // default to client.email, allow override
  "subjectOverride": "...",     // optional
  "bodyOverride": "..."         // optional, for the existing composer UX
}
```

`tier: "late-notice" | "suspension-warning" | "account-suspended"`. Server: validates the locations
really are delinquent at that tier (don't trust the client), renders the per-tier template with the
location data, sends via nodemailer, and **logs to the existing `billing_emails` table** (extend it
+ add a write proc — see §7; nothing logs dunning sends today).

### Reuse

`overdue-email.js` / `stripe-billing.js` already build subject/body and call a send route — point
them at the new endpoint and pass `tier` + `locationIds`.

---

## 7. Data-model changes

Minimal. Most data lives in Stripe.

1. **Extend the existing `billing_emails` table** (`tsr_schema.sql:56` — today just
   `id, client_id, addresses, sent, opened, ts`, and **unused**: no proc writes it). Add columns so
   the audit trail records *what* was sent, and add a `saveBillingEmail(...)` proc (none exists):
   - `tier` varchar (late-notice / suspension-warning / account-suspended)
   - `location_ids` varchar/JSON (which locations were named)
   - `subject` varchar
   - `status` (sent / failed) + `error`
2. *(Phase 2 only)* a `payment_status` + `days_delinquent` (+ `last_payment_failure_at`) on the
   `client_billing_locations` row, populated by webhooks. (Stripe stays source of truth; this caches it.)
3. **Audit `client_billing_locations` coverage** (not a schema change, a data task) — every
   actively-billed location should have a row, else it won't resolve to a Stripe id and will be
   invisible to delinquency detection. Secondarily, confirm subs carry `metadata.location_id` for
   multi-sub customers.

No change needed to `client` or `location` for phase 1.

---

## 8. Admin UI changes (the Clients view)

Build on `clients-page.js` — the card grid, filter panel, and billing rollup already exist.

1. **Delinquency badge per client card** — driven by the new `/billing/delinquency` data. Show the
   worst tier across the client's locations (e.g. red "Suspended", amber "Suspension Warning",
   yellow "Late"). The page already renders a billing-status indicator; swap in the tier.
2. **"Delinquent only" filter** — add to the existing filter panel (search/status/sort already
   there).
3. **Per-location delinquency in the expanded card** — the card already lists locations; annotate
   each delinquent one with days-past-due + amount. These checkboxes feed `locationIds`.
4. **Dunning action** — a "Send Notice" control on the client card opening a dialog that:
   - pre-selects the delinquent location(s) (editable),
   - pre-selects the tier from the computed worst tier (overridable),
   - shows a **preview** of the rendered email (reuse the `overdue-email.js` composer),
   - confirms → `POST /api/billing/dunning/send`.
5. **Service-layer file** — add `src/billing/dunning.service.js` following the
   `dns-admin.service.js` pattern (`getJson`/`sendJson` wrappers) instead of scattering raw
   `fetch`. Endpoints: `GET /billing/delinquency`, `POST /billing/dunning/send`,
   `GET /billing/dunning/history/:clientId`.

No nav changes — Clients is already a registered route/page.

---

## 9. Security & correctness must-fixes (do before shipping)

These exist today and become materially worse once we expose delinquency data and a send-email
trigger:

1. **Hardcoded Stripe *live* secret key in source** (`billing.routes.js:5`, `client.routes.js:7`).
   Move to env (`auth.json`/process env), rotate the exposed key.
2. **Hardcoded Gmail credentials in source** (`billing.routes.js`, `tsr.routes.js`). Move to env;
   consider a real ESP (SendGrid/Mailgun) for deliverability — dunning mail to many recipients from
   a single Gmail account risks spam-foldering / rate blocks.
3. **`/billing/*` routes are unauthenticated.** A dunning + delinquency surface *must* be behind
   auth. There's a `makeRequireAuth(ss)` middleware in `auth/auth.routes.js:84` (exported as
   `requireAuth`) — gate the new (and ideally existing) billing routes with it. Cross-reference the
   standing [backend OAuth2 hardening TODO] and the additive-only bar used for the TLS/DNS work.
4. **Server-side validation of tier + delinquency** before sending — never let the client assert
   "this location is 30 days late." Recompute from Stripe at send time.
5. **Idempotency / double-send guard** — check `billing_emails` so an operator can't fire three
   "Account Suspended" emails by double-clicking; surface "last sent" in the dialog.
6. **OpenAPI + ESP pin** — new `api.thesportsremote.com` endpoints 404 until
   `cloud/openapi-endpoints/tsr-backend-openapi.yaml` is updated **and** the ESP version pin is
   bumped + pod rolled. Budget for this per the known gateway gotcha.
7. **Fix the broken `/billing` prefixes** — `stripe-billing.js` / `overdue-email.js` hit
   `/api/subscriptions`, `/api/invoices/:id`, `/api/statement/send/past-due/:id`, `/api/send-email`,
   none of which exist (real routes are under `/api/billing/*`; `/send-email` has no backend at
   all). The existing "send past-due" / "send billing email" buttons are dead today. Route the new
   dunning UI through `dunning.service.js` (§8) so paths live in one place.

---

## 10. Open questions for Bryan

1. **Tier thresholds** — are 1–14 / 15–29 / 30+ days right? Keep the 3-day grace and 10% late fee
   from `overdue-email.js`?
2. **Does "Account Suspended" actually suspend service** (disable receivers/location), or is phase 1
   email-only with real suspension deferred?
3. **Recipients** — send to `client.email` only, or also per-location contacts? Is there a separate
   billing-contact field anywhere, or is `client.email` the only address we have?
4. **Manual vs automatic** — phase 1 is operator-triggered from the Clients view. Do you eventually
   want scheduled auto-dunning (which forces Option B webhooks + a cron)?
5. **`client_billing_locations` coverage** — does every billed location have a row, or are some
   billed only at the org-level `client.stripe_id` / not yet mapped? Determines whether per-location
   naming is reliable. Also: is each `cbl.stripe_id` a per-location **Customer** or a
   **Subscription** (usage implies Customer — confirm against live Stripe)?
6. **Late fees in dunning** — should the dunning email include the 10% late fee, and does that get
   pushed to Stripe as an invoice item, or is it just stated in the email?

---

## 11. Suggested phasing

- **Phase 0 — hardening (blocker):** secret keys → env + rotate, Gmail creds → env, auth-gate
  `/billing/*`. Small, but everything else rides on it.
- **Phase 1 — read path:** `GET /billing/delinquency` (Option A, per-location tier compute) +
  Clients-view badges, "delinquent only" filter, per-location annotations. Pure read; no emails
  yet. Delivers goals #1 and #2.
- **Phase 2 — send path:** per-tier templates, `POST /billing/dunning/send` with server-side
  validation, **extend `billing_emails`** + add a `saveBillingEmail` proc, the dunning dialog
  (tier + location select + preview/confirm). Delivers goal #3.
- **Phase 3 — automation/scale (optional):** Stripe webhooks + persisted `payment_status`,
  scheduled reminders, real service-suspension on the top tier.

---

### Key file index

**Admin:** `src/clients/clients-page.js`, `src/billing/{client-billing,stripe-billing,overdue-email}.js`,
`src/navigation/side-nav.js`, `src/app/tsr-app.js`, `src/locations/dns-admin.service.js` (service pattern).
**Backend:** `app/billing/billing.routes.js`, `app/clients/client.routes.js`,
`app/auth/auth.routes.js` (`makeRequireAuth`, line 84), `email-templates/past-due/`.
**Schema (`_db/tsr_schema.sql`):** `client.stripe_id` (org Customer, L121),
`client_billing_locations` (per-location `client_id/location_id/stripe_id`, L135),
`billing_emails` (audit, L56 — exists but unused, extend it), procs `getClients` (L3526) /
`getAllClients` (L3090). Secondary per-venue link: Stripe `subscription.metadata.location_id`.
**Gateway:** `cloud/openapi-endpoints/tsr-backend-openapi.yaml` (+ ESP pin).
</content>
</invoke>
