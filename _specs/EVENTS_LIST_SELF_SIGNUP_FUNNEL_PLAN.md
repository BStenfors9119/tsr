# Events-List Self-Signup Funnel — Runbook

> **Status:** in progress. Written 2026-06-25. Updated 2026-06-26 (step-1 DB migration written; tier/status split + package-as-preference settled — see the 2026-06-26 update block below).
>
> ### Update 2026-06-26 — two decisions settled while kicking off step 1
> 1. **Tier lives in a NEW `location.tier` column, NOT `location.status`.** `location.status`
>    already exists as `int DEFAULT '1'` with live semantics (procs filter `WHERE status = 1 or
>    status = 4`) — it is the payment **lifecycle** flag. So we keep them orthogonal:
>    `tier` = *which product* (`free` | `starting_lineup` | `main_event`); `status` (+ Stripe/`cbl`)
>    = payment lifecycle (`suspended`, comp/alternate-pay, …). `suspended`/`comp` are NOT tier values.
>    The free-funnel gate just checks `tier = 'free'` vs `tier <> 'free'`. Migration written:
>    `_db/migrations/events_signup_free_tier.sql` (additive column + fail-closed backfill of existing
>    rows to `main_event`; deployable on its own, nothing reads it yet). Everywhere this doc says
>    `location.status` for the funnel tier, read **`location.tier`** with values `free`/`starting_lineup`/`main_event`.
> 2. **Package selection is a FILTER PREFERENCE, not an entitlement gate.** A free-tier venue picks the
>    packages it actually subscribes to so the print sheet *defaults* to just its channels — but it may
>    still print channels on packages it hasn't selected if it wants. Package management is **identical**
>    for free and paying venues (same picker, same `location_provider_packages` storage, same UI); "free"
>    only gates receivers/channel-changing + Stripe, never package management. This matches the backend
>    today: `games.api.js` returns **every** forecast channel and *tags* each with its package (it does not
>    drop unsubscribed-package channels), so the print UI does the filtering as a preference and
>    "show everything" stays possible. (The `lineupResolver.js` auto-tune path *does* treat packages as
>    entitlement, but that's the paid channel-changing feature, irrelevant to free print.)
> **Goal:** Let *anyone* (clients and non-clients) self-serve sign up to use the
> **events-list printing** feature as a free, no-friction entry point into TSR —
> the lead magnet that produces the *"man, I could change the channels with this too"*
> upsell into a paying receiver client.

---

## 1. The model (why it's built this way)

The whole point of the funnel is that converting a free user to a paying receiver
client is a **flip, not a migration**. So a self-signup creates a **real free-tier
`client` + `location`** from minute one — using the **existing** account tables, never
the anonymous `public_users_profiles` track that `mobile-social` uses.

- Free signup → real `client`, real `location` (their venue), **no receiver, no Stripe**.
- **Entitlement is per-LOCATION, not per-client.** Billing is per location, so a single
  client can hold a **mix**: some locations activated (paying), others on the free
  printing tier. Multi-venue is **free by default** — adding venues costs nothing; only
  *activating* one bills.
- Upsell → Admin "Activate" button mints the per-location Stripe customer
  (`cbl.stripe_id`) + "TSR Channels" subscription and registers a receiver against the
  **already-existing** location. Activating one location never touches the others.

**No new tables.** "Private tables" only ever meant the existing `client` /
`location` / `users_client_locations` tables (vs. the public anonymous track).

**Explicit tier, not inference.** Each location carries an explicit `location.tier`
field (`free` → `starting_lineup`/`main_event`). We do **NOT** infer "free" from
"has zero receivers" — that conflates entitlement with hardware and would bite the
moment a beta tester or an alternate-payment venue exists (paid, but no receivers).
Payment lifecycle (suspended/comp) is tracked separately on `location.status`.

### Decisions locked
| Decision | Choice |
| --- | --- |
| List depth | **Venue-specific** channel numbers (reuse `mobile-social` zip→provider→lineup picker) |
| Signup friction | **Social OAuth** (Google/Apple) → then a **"venue basics"** form |
| Email verification | **Required** before the venue/lineup is saved (junk-account guard) |
| Multi-venue | **Free by default** — a client may hold unlimited locations at no cost |
| Entitlement granularity | **Per-LOCATION** (billing is per location); a client can mix free + active venues |
| Tier model | **Explicit per-location `location.tier`** (`free`/`starting_lineup`/`main_event`) — value set below. NOT inferred from receiver count. Orthogonal to the existing `location.status` lifecycle int. |
| Stripe | **Deferred** — no Stripe at signup; created per-location by an Admin **"Activate"** button at upgrade |
| Gating | **Open self-serve**, free tier |
| Package selection | **Filter preference, not an entitlement gate.** Free venues pick their packages to default the print sheet to their channels but may still print others; package management is identical to paid (see update block §2) |
| Staff/user registration | **Free = open join, NO access_key, unlimited users** (max temptees). **On activation** the gate locks: new users must supply the `access_key`; existing non-admin users go pending until an admin approves them (see §1 Access model) |
| Surfaces | **Both** — `www` markets + deep-links; `pwa` hosts the actual tool (see §6) |
| Tables | **Existing only.** Add `location.tier`; keep `client.stripe_id`/`cbl` nullable for free. No new tables |

### `location.tier` value set (settled 2026-06-26)
`tier` = which TSR **product** the venue is on. Orthogonal to `location.status` (the
existing int payment-lifecycle flag) and to Stripe/`cbl`. Default `'free'`.

| Value | Meaning |
| --- | --- |
| `free` | Default at self-serve signup. Events list + printing only. No Stripe, no receiver. Package selection is a filter preference here (see update block §2) — not an entitlement gate. |
| `starting_lineup` | Paid: Starting Lineup product tier. Flipped from `free` by Admin "Activate". |
| `main_event` | Paid: full Main Event product tier. Flipped from `free` by Admin "Activate". |

**Payment lifecycle is NOT a tier.** `suspended` (billing lapsed → dunning,
`CLIENT_DELINQUENCY_DUNNING_PLAN.md`) and comp/alternate-pay stay on `location.status`
(+ Stripe/`cbl`). A venue's tier says *what product*; its status says *whether it's paid up*.

*(Optional, deferred: a `client.source='self_signup'` flag purely for funnel analytics — not required for behavior.)*

### Access model — user join, by location tier (settled)
The `access_key` gate and admin-approval flip **at activation**. Mechanism uses existing
schema: `location.access_key` (gate) + `location_devices.active` (approval flag) +
`location_devices.tsr_admin` (who's exempt).

| Phase | New user joining | Existing non-admin users |
| --- | --- | --- |
| `tier='free'` (open) | **No access_key required.** Register freely; lands `active=1`. Unlimited users. | n/a |
| → on **activation** (`free`→ paid tier) | Must supply the location's **`access_key`** to join. | All `tsr_admin=0` devices flipped to `active=0` → **pending admin approval**. Admins (`tsr_admin=1`) unaffected. |
| paid (`tier <> 'free'`) | access_key required. | Admin re-activates each from the Clients/Locations admin UI. |

- **Enforcement point:** the registration endpoint **skips the access_key check when
  `location.tier='free'`** and enforces it otherwise. (No second endpoint needed.)
- **Why:** the free tier is low-stakes (view/print only), so keep it frictionless; once a
  venue can change real channels you don't want everyone who joined during the open phase
  holding control — hence key-gate new joiners + admin-approve the pre-existing ones.

### Confirmed facts
- **Receiver-count gating is mobile-only.** Backend `/locations/:clientId` →
  `getAllClientLocations()` returns **all** locations with no receiver join. The
  "1-or-many receivers → different screen" check lives **client-side in the mobile
  operator app only**. The **PWA gets every location regardless of receivers** → free,
  receiver-less locations load and print fine. (verified 2026-06-25)
- **Staff registration on free locations is open and uncapped** — no access_key required
  while `tier='free'`; the access_key gate + admin-approval kick in only at activation.
  See §1 Access model. (settled 2026-06-25)

---

## 2. The flow

```
DISCOVERY (www teaser, SEO) ──"Print free channel sheets for your venue"──┐
                                                                       ▼
[1] SOCIAL OAUTH (Google/Apple) ── Firebase uid → deviceId firebase.<uid>
                                                                       │
[1b] EMAIL VERIFICATION  (required before venue/lineup is saved)       ▼
                                                                       │
[2] VENUE BASICS  "so TSR can customize your experience"               ▼
        create  client  (name,email,address, stripe_id=NULL)
              + users_client_locations link (this user OWNS this client)
                                                                       │
[3] ZIP → PROVIDER → LINEUP   (lifted from mobile-social/firstLaunch)  ▼
        GET /api/cities/zip/{zip}/city/abc → city + providers
        pick provider → lineup_id, city_id, importFolder, provider
                                                                       │
[4] create  location  (client_id, venue name, city_id, lineup_id,     ▼
              provider, packages, tier='free')
              — NO receiver. Open join: staff self-register, NO access_key
                required while free (unlimited users).
                                                                       │
   ┌── ADD ANOTHER VENUE (self-serve, NEW) ── loop back to [3] ────────┤
   │     unlimited free locations under the same client                │
   └───────────────────────────────────────────────────────────────────
                                                                       │
[5] EVENTS + PRINT  (existing, unchanged) — per selected free location ▼
        GET /api/games/stream/forecast?forecastInfo={lineupId,cityId,provider,tzOffset,daysOut}
        → print-sheet.js / pdf-export.js render venue-branded sheet
                                                                       │
        ──── engineered "I could change channels too" moment ──────────┤
                                                                       ▼
[6] UPGRADE  (PER-LOCATION)  Admin clients page → "Activate" a location
        → create a Stripe CUSTOMER for THIS location (its own customer + billing email)
              → link via client_billing_locations(location_id, stripe_id)   [cbl]
        → add the "TSR Channels" subscription on that customer
        → flip location.tier free→paid (starting_lineup/main_event), register a receiver to THAT location
        → ACCESS LOCKDOWN (see §1 Access model):
              · enforce access_key for NEW joiners from now on
              · flip existing non-admin location_devices to active=0 (pending admin approval)
        → other free locations under the same client are untouched
        NOTE: billing is PER-LOCATION in Stripe (one customer per location), not
              per-client — matches existing getLocationBillingStripeId / dunning.
              client.stripe_id stays NULL; it is not used for invoicing.
```

---

## 3. Reused vs. new

### Already built — reuse as-is
- **Picker UX + endpoints:** `mobile-social/app/firstLaunch/*`
  (`firstLaunch.hooks.js`, `firstLaunch.pres.js`), `mobile-social/app/store/cities.hooks.js`,
  `providers.hooks.js`. Endpoint `GET /api/cities/zip/{zip}/city/abc` → `{city, providers[]}`.
- **Venue-specific game→channel join:** `GET /api/games/stream/forecast` (+ `/api/games/forecast`)
  via `lineup_id` + `city_id` + `provider`, package-filtered by
  `backend/app/locations/lineupResolver.js`.
- **The print feature (entire):** `pwa/src/print/print-sheet.js` (desktop `@media print`
  + mobile jsPDF), `pwa/src/print/pdf-export.js`. Entry: `printEventSheet(list, {scope})`
  from `pwa/src/events/events.pres.js`. Time-grouping `pwa/src/events/grouping.js`,
  league icons `pwa/src/events/league-icons.js`.
- **Events display:** `pwa/src/events/events.container.js` + `listings.service.js`
  already build `forecastInfo` from a location and render the list.

### New work
1. **DB (`_db/migrations/`):** add `location.tier` (varchar, default `'free'`; values
   `free`/`starting_lineup`/`main_event`). Keep `client.stripe_id` / `cbl` nullable so a free
   client/location can exist pre-Stripe. Migration `events_signup_free_tier.sql` **(DONE
   2026-06-26 — additive column + fail-closed backfill; deployable standalone)**. **No new
   tables; no inference of tier.**
2. **Backend — self-serve free client creation:** new path (e.g. `POST /api/clients/free`)
   that creates a `client` with **no Stripe customer**, gated by the verified Firebase
   idToken (require `email_verified`). Today's `POST /api/clients`
   (`backend/app/clients/client.routes.js` ~L96-123) *always* creates a Stripe customer —
   do **not** reuse it directly. New/forked proc off `saveClient` to allow `stripe_id` NULL.
3. **Backend — self-serve location creation (signup AND add-another):** create a `location`
   for the client with `tier='free'`, **no receiver** (the operator path in
   `backend/app/locations/locations.routes.js` ~L376 assumes one; drop that requirement).
   One endpoint serves both first-venue and the **"add another venue"** flow. Reuse the
   save-location proc for the receiver-less, free case. (access_key can be generated and
   stored but is **not enforced** while free — see item 3b.)
3b. **Backend — status-aware join gate (`location_devices`):** modify the device-registration
   path (`POST /api/locations/:locationId/devices`) so the **access_key check is SKIPPED when
   `location.tier='free'`** (open join, lands `active=1`, unlimited users) and **enforced
   otherwise**. This is intentional funnel surface — every staff login while free is a temptee.
6b. **Backend — activation access-lockdown (part of the Activate endpoint):** when flipping a
   location `free`→`active`/`comp`, set `location_devices.active=0` for all `tsr_admin=0`
   rows on that location (existing non-admins → pending). Admins untouched. From then on the
   access_key is enforced for new joiners (item 3b).
6c. **Admin — approve pending users:** Admin Clients/Locations UI to re-activate
   (`location_devices.active=1`) the pending non-admin users after activation.
4. **Backend — owner location resolution:** events tool must resolve venue(s) from the
   **owner**, not a registered device:
   `getUserByFBUUID(uid)` → `client_id` → `GET /api/locations/:clientId` → pick location →
   `forecastInfo`. (All endpoints exist; only the wiring is new. Confirmed: this route does
   NOT gate on receivers — see §1 Confirmed facts.)
5. **Signup UI (new):** OAuth → email verify → venue-basics form → lifted zip/provider/lineup
   picker → land in events/print. Plus an in-app **venue switcher + "Add venue"** for
   multi-venue clients. Surface(s) per §6.
6. **Admin "Activate" button + endpoint (PER-LOCATION Stripe customer):** for a chosen
   *location*, the endpoint must:
   (a) create a Stripe **customer for that location** (its own customer + billing email) and
       link it via **`client_billing_locations`** (`cbl.location_id` → `cbl.stripe_id`).
       This matches production: `getLocationBillingStripeId()` + all invoicing/dunning key off
       the per-location customer, **not** `client.stripe_id` (which stays NULL and is unused here).
   (b) add the **"TSR Channels" subscription** on that customer;
   (c) flip `location.tier` `free`→ the purchased paid tier (`starting_lineup`/`main_event`) and unlock receiver registration for THAT location only.
   Each activation is **independent** — there is no shared client-level Stripe object to create
   once or reuse; activating a 2nd location simply creates a 2nd per-location customer.
   Must be **idempotent** per location (re-activating an already-active location must not
   create a duplicate `cbl` customer). Lives on the Admin **Clients/Locations** view
   (ref tree: `/var/home/bstenfors/dev/tsr-admin/src`).
   *(Verified against `backend/app/billing/billing.routes.js` + `client.routes.js:96` — 2026-06-25.)*
7. **Gateway:** add every new endpoint to
   `cloud/openapi-endpoints/tsr-backend-openapi.yaml` (unique operationId), redeploy
   OpenAPI, **bump the ESP `--version` pin** in `deploy-back-end.yaml` + roll the pod —
   else new endpoints 404 ("not defined by this API").

---

## 4. Task checklist (follow order)

- [x] **DB:** write `_db/migrations/events_signup_free_tier.sql` — add `location.tier`
      (varchar, default `'free'`; `free`/`starting_lineup`/`main_event`) + fail-closed backfill of
      existing rows to `main_event`; confirm `client.stripe_id` / `cbl` already nullable (both are).
      No new tables. **DONE 2026-06-26, pending Bryan running it in DBeaver.**
- [ ] **DB:** fork/extend `saveClient` proc to accept `stripe_id NULL` (free, no Stripe).
- [ ] **DB:** confirm save-location proc can insert a receiver-less, `tier='free'`
      location (used by signup and "add another venue"). NOTE: today's `saveLocation` proc
      does NOT set `lineup_id`/`city_id`/`tier` — the free-location path must add these.
- [ ] **Backend:** `POST /api/clients/free` (Firebase-token gated, `email_verified`, no Stripe).
- [ ] **Backend:** create-location-for-free-client (no receiver, tier=free) —
      serves both first venue and add-another-venue.
- [ ] **Backend:** make `POST /api/locations/:locationId/devices` **skip the access_key check
      when `location.tier='free'`** (open join, `active=1`, uncapped); enforce it otherwise.
- [ ] **Backend:** owner→location resolver glue (getUserByFBUUID → client_id → all locations).
- [ ] **Backend:** Admin "Activate" endpoint — create **per-location** Stripe customer + link
      via `client_billing_locations`, add "TSR Channels" sub, flip `location.tier`→paid tier,
      unlock receiver registration. **+ access-lockdown:** set `location_devices.active=0` for
      `tsr_admin=0` rows on that location. Idempotent per location.
- [ ] **Admin:** UI to approve/re-activate pending non-admin users post-activation
      (`location_devices.active=1`).
- [ ] **OpenAPI:** add all new paths, redeploy, bump ESP pin, roll pod.
- [ ] **UI:** signup flow (OAuth → venue basics → picker) on chosen surface(s).
- [ ] **UI:** point events/print at the owner's resolved location (not device-store).
- [ ] **Admin:** "Activate" button on Clients view wired to the new endpoint.
- [ ] **Test:** full cold path — stranger → OAuth → venue → lineup → print sheet → Activate → receiver.

---

## 5. Watch-outs (from prior sessions / memory)

- **OpenAPI + ESP pin** must both update or the gateway 404s. (backend-openapi-yaml-keep-in-sync,
  backend-cloud-endpoints-esp-version-pin)
- **PWA dev hits the *production* API** — backend changes need deploy to test from the PWA;
  curl prod to diagnose; `CALL` proc rows come back as `resp.data[0]`. (pwa-dev-hits-production-api)
- **Firebase deviceId** is `firebase.<uid>` (dot). Don't touch `getLocationByDeviceId`
  (mobile depends on it). (auth-firebase-deviceid-separator)
- **Backend is mostly open / admin sends no auth.** New self-serve *creation* endpoints
  must be tied to the verified Firebase token so a stranger can't mint clients for others.
  Don't lock out field receivers/mobile. (backend-oauth2-hardening-todo)
- Keep changes **strictly additive** — no existing proc/endpoint/receiver/mobile path
  should change behavior. (receiver-tls-dns-field-safety bar)
- **Getting LINEUPS needs no backend** — the ZIP→provider/lineup list is the existing prod
  `GET /cities/zip/...` (merges TV Media providers). The PWA picker calls it directly.
- **VERIFY-AT-TEST only — TV Media listings *content* feed.** The third-party schedule source is
  **TV Media**. Separately from the lineup list, the actual *listings feed* (game data) is cached to
  GCS (`{importFolder}/{provider}.json`) — historically by `PUT /providers/providerId/:id` →
  `downloadTvMediaFeed()` (which also runs `createPublicUser`, the anonymous track we avoid). For
  *known* lineups the feed likely already exists, so do **NOT** build a feed-download step
  preemptively. **Only if** a brand-new ZIP's print sheet comes back empty at test time, have the
  free-location create call the feed side-effect (`activateProviderByID` + `providerFileExistsInGCS`
  + `downloadTvMediaFeed`, all in `providers.api.js`) **minus** `createPublicUser`. The PWA picker
  already harvests `cableNetworkId/cityId/importFolder/lineupId/provider` so this stays possible
  without a contract change.

---

## 6. Surfaces (recommendation)

- **`www`** — public, SEO-friendly marketing pitch + "Start free" CTA. Cold discovery only;
  it does **not** duplicate the tool. Deep-links into the PWA.
  **DONE 2026-06-26 (teaser landing page):** route `/free-channel-sheets` (`tsr-game-sheets`,
  `src/game-sheets/{container,pres}.js` — internal names kept; user-facing copy says "Channel
  Sheets"), in nav as "Channel Sheets", added to `sitemap.xml`, full
  SEO title/description. CTAs deep-link to `PWA_SIGNUP_URL = https://tsr.sodapopsystems.com/#signup`
  (the PWA `#signup` view is a later step; PWA falls back to default until it ships). Leads with the
  package-as-preference angle ("see only the channels you actually carry") + the channel-control
  upsell seed. Builds/lints/tests green. Deployable standalone (own Docker image, no backend dep).
- **`pwa`** — the actual OAuth → picker → events/print tool. It's installable and already
  *is* the receiver-management app, so the same surface literally **grows the
  channel-changing buttons** at upgrade. Tightest funnel.

---

## 7. Key references

| What | Where |
| --- | --- |
| Zip→provider→lineup picker | `mobile-social/app/firstLaunch/*`, `app/store/{cities,providers}.hooks.js` |
| Forecast (game→channel) | `GET /api/games/stream/forecast`; `backend/app/game/games.api.js`, `app/locations/lineupResolver.js` |
| Print sheet / PDF | `pwa/src/print/print-sheet.js`, `pwa/src/print/pdf-export.js`; entry `events.pres.js` |
| Today's client create (Stripe customer → `client.stripe_id`) | `backend/app/clients/client.routes.js` ~L96-123 |
| **Per-location Stripe billing** (the real model) | `backend/app/billing/billing.routes.js`; proc `getLocationBillingStripeId(locationId)`; table `client_billing_locations` (`location_id`→`stripe_id`) |
| Location create (operator) | `backend/app/locations/locations.routes.js` ~L376 |
| User↔client↔location | tables `client`, `location`, `users_client_locations`; proc `getUserByFBUUID` |
| Admin Clients view | `/var/home/bstenfors/dev/tsr-admin/src` (reference for Lit rewrite) |
| OpenAPI / ESP pin | `cloud/openapi-endpoints/tsr-backend-openapi.yaml`, `deploy-back-end.yaml` |
