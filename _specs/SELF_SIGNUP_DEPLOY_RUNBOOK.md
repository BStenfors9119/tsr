# Self-Signup Funnel + Admin Features — Deploy Runbook

> **Written 2026-06-27.** Covers everything built across the self-signup funnel work:
> free-tier signup, owner-admin, change-provider, cross-city fix, packages scoping,
> admin location switcher / Add Venue, QR staff onboarding, and Profile UI (help
> dialog, install pane). Companion docs: `EVENTS_LIST_SELF_SIGNUP_FUNNEL_PLAN.md`.
>
> Everything below was code-complete and built/validated green. Submodule edits are
> committed locally; this runbook is the **deploy** sequence for the running services.

---

## 0. Deploy order (safe sequence)

Each layer is independently safe — a partial state only affects the *new* funnel/admin
features, never field receivers or the shipped mobile app (all changes are additive;
the two procs that mobile depends on — `saveLocation`, `getLocationByDeviceId` — were
widened backward-compatibly).

```
1. DB migrations (DBeaver)        ── procs/cols the backend calls
2. Backend (Node) redeploy        ── new routes + logic
3. OpenAPI redeploy + ESP pin bump ── new gateway paths (else 404 at gateway)
4. PWA deploy                     ── the UI
5. www marketing deploy (optional) ── channel-sheets teaser pages
```

If backend ships before a proc exists → that endpoint 500s (no one's using it yet).
If OpenAPI lags → the new path 404s at the gateway. Either way nothing in the field breaks.

---

## 1. DB migrations (run in DBeaver — no `DELIMITER`)

All written DBeaver-style (no `DELIMITER`; Execute SQL Script / Alt+X, or Ctrl+Enter
inside a `CREATE PROCEDURE` block). **Procs are drop-and-recreate = re-runnable.**
Column `ALTER`s are NOT re-runnable: a "Duplicate column name" error just means it's
already applied — skip that line.

| # | File | What | Status |
| --- | --- | --- | --- |
| 1 | `events_signup_free_tier.dbeaver.sql` | `location.tier` column + fail-closed backfill | **Likely already applied** (first batch) |
| 2 | `events_signup_free_venue_proc.dbeaver.sql` | `saveFreeVenue` proc (free client+location) | **Likely already applied** (first batch) |
| 3 | `getlocationbydeviceid_allow_no_receiver.sql` | widen `getLocationByDeviceId` (no-receiver venues) | **Applied** (sign-in confirmed working) |
| 4 | `getcitybyziporname_prefer_exact.sql` | `getCityByZipOrName` best-match ordering (cross-city) | **Applied** ("that worked") |
| 5 | `savelocation_add_lineup.sql` | `saveLocation` + conditional `lineup_id`/`city_id` (change-provider) | **PENDING — run this** |

**To apply now:** run **#5 `savelocation_add_lineup.sql`** (the only outstanding one).
If unsure about #1–#4, re-run the proc ones safely; for #1's `tier` ALTER, a duplicate-column
error confirms it's already there.

No DB migration is needed for the QR-onboarding join endpoints (they reuse `saveLocationDevice`).

---

## 2. Backend (Node) redeploy

Redeploy `backend/` so these land (all in `app/locations/locations.routes.js`,
`app/providers/providers.api.js`):

- **Cross-city fix** (`providers.api.js`): `mergeProviders` now prefers the fresh TV-Media
  lineup for the queried ZIP (stale/seeded lineups self-heal on next lookup).
- **Change-provider** (`locations.routes.js`): `POST`/`PUT /locations` pass `lineupId`/`cityId`
  to `saveLocation`; `PUT` FCMs `app_notifications.<locationId>` when a lineup is supplied.
- **Business name**: `POST /locations/free` names the client from `businessName` (falls back to venue name).
- **Owner-admin**: `POST /locations/free` registers the signup creator's device as active admin
  server-side (from the verified token).
- **QR onboarding** (NEW endpoints): `GET /locations/:locationId/join-token` (admin-gated mint,
  signed JWT) + `POST /locations/join` (verify token → register device as general user).

> The first batch (`/locations/free` + `saveFreeVenue`) is already deployed; this redeploy is
> everything added since.

---

## 3. OpenAPI redeploy + ESP pin bump (REQUIRED for the join paths)

`cloud/openapi-endpoints/tsr-backend-openapi.yaml` gained two paths this session that are
**not yet on the gateway** — they 404 until redeployed:

- `POST /locations/join` (`operationId: joinLocation`)
- `GET /locations/{locationId}/join-token` (`operationId: getLocationJoinToken`)

(`POST /locations/free` was deployed in the first batch — already live.)

Steps (per `backend-openapi-yaml-keep-in-sync` / `backend-cloud-endpoints-esp-version-pin`):
1. Deploy the OpenAPI config (`gcloud endpoints services deploy …`) → note the new config id.
2. Bump the ESP `--version` pin in `cloud/.../deploy-back-end.yaml` to that config id.
3. Roll the gateway pod.

**Verify:** `curl -s -o /dev/null -w "%{http_code}" -X POST https://api.thesportsremote.com/api/locations/join`
should return **401** ("Missing bearer token") — NOT 404. (404 = OpenAPI/ESP not updated.)

---

## 4. PWA deploy

Deploy `pwa/` (Docker image / host). New/changed since the last PWA deploy — all additive:

- **Signup wizard** `src/signup/*` (OAuth → venue basics incl. Business Name → ZIP → provider),
  `#signup` deep-link, "Print Channels" first-launch tab, phone-layout default.
- **Change Provider** dialog in Location Details (`location-details.*`, reuses `venue-lineup-picker`)
  + `tsr-location-update` FCM reload handler in `main.js`.
- **Packages scoped to provider** (`packages-store.js` + `location-details.container.js`).
- **Admin location switcher + Add Venue** in Profile (`profile.view.js`, reuses the signup wizard
  in `mode="add-venue"`).
- **QR staff onboarding**: `src/join/*` (`#join?t=&name=` minimal join screen), Users-tab QR now
  mints a signed token (`users.service.js` + `location-users.*`).
- **Profile UI**: tabbed Help dialog (`help/help-browse-dialog.js`), collapsible "Install the app"
  pane (`components/install-instructions.js`).
- White-on-dark brand logo fix.

PWA dev hits the **production** API, so most of this was testable pre-deploy; the create/join/
change-provider paths only work once §2–§3 are live.

---

## 5. www marketing deploy (optional, independent)

`www/` (own Docker image, no backend dependency): the **FREE channel-sheets teaser**.
- New route `/free-channel-sheets` (`src/game-sheets/*`), nav label "Channel Sheets", added to
  `sitemap.xml`, SEO title/description.
- Home hero gained a **"Print FREE Channel Sheets"** button (`home.pres.js`).
- CTAs deep-link to `https://tsr.sodapopsystems.com/#signup`.

---

## 6. Post-deploy verification

1. **Gateway smoke** (no auth → 401, not 404):
   - `POST /api/locations/free`, `POST /api/locations/join`, `GET /api/locations/22/join-token`.
2. **Signup**: `tsr.sodapopsystems.com/#signup` (full reload) → OAuth → basics → ZIP → provider →
   creates venue, lands on events/print, **creator is admin** (Profile shows the Admin badge +
   "Your Venues" card).
3. **Change Provider**: Location Details → Change Provider → new lineup persists; a 2nd signed-in
   device at the venue reloads (FCM).
4. **Cross-city**: re-run the picker on `66204` → DirecTV no longer `36405D`; KC games.
5. **Add Venue**: Profile → Your Venues → + Add Venue → creates under the same client; switcher lists both.
6. **QR onboarding**: Users tab → Add → scan/open `#join?t=…` on a 2nd account → sign in → lands in
   the venue as a **general user**; appears in the admin's Users list to promote.
7. **Empty-sheet check**: a brand-new ZIP's print sheet should populate; if empty, the TV-Media
   listings feed wasn't cached — see the funnel plan's "VERIFY-AT-TEST" note.

---

## 7. Rollback

- **DB**: the proc migrations are drop-and-recreate; to roll back, re-apply the prior proc body
  (the live `saveLocation` / `getLocationByDeviceId` / `getCityByZipOrName` bodies are recoverable
  from `_db/tsr_schema.sql` + the prior migration files). The `location.tier` column is additive —
  leave it (nothing breaks if unread).
- **Backend / OpenAPI**: redeploy the prior image / OpenAPI config + ESP pin.
- **PWA / www**: redeploy the prior image.

---

## 8. Deferred / not in this deploy

- **Admin "Activate"** (free→paid): per-location Stripe customer + "TSR Channels" sub + access-key
  lockdown. Spec in `EVENTS_LIST_SELF_SIGNUP_FUNNEL_PLAN.md` §6/§6b/§6c. Not built.
- **TV Media listings-feed download** for brand-new ZIPs — only if §6 step 7 shows empty sheets.
- **Multi-venue owner→location via `getUserByFBUUID`** — not needed; the device→client_id path covers it.
