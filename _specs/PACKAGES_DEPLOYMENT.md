# Packages & Channels — Deployment Runbook

Deploy the DirecTV package→channel filtering feature. All code is written and
reviewed; this is the order-of-operations to get it live. Companion design doc:
`_specs/DIRECTV_PACKAGE_CHANNELS_PLAN.md`.

**Big picture:** populate three tables (`provider_packages`,
`city_provider_package`, `provider_package_channel`) so the listings pipeline +
PWA filter games by the packages a venue actually subscribes to. No schema change
— only a seed, new stored procs, new backend endpoints, a PWA filter fix, and an
admin page.

> Sequencing matters: **DB → backend → import → PWA**. The import script and the
> admin page both call the new backend endpoints, so the backend must be deployed
> first. Backend can't be tested locally (apps hit prod) — verify against prod
> after each step.

---

## Pre-flight

- [ ] Confirm the changed files are committed in each submodule (commit/push from
      inside each submodule, not the meta-repo root):
  - `backend/` — `app/packages/{packages.api.js,packages.routes.js}`,
    `app/providers/{providers.api.js,providers.routes.js}`
  - `pwa/` — `src/location/{packages-store.js,package-access.js}`
  - `admin/` — `src/packages/packages-page.js`, `src/app.js`,
    `src/navigation/side-nav.js`
  - `cloud/` — `openapi-endpoints/tsr-backend-openapi.yaml` (new paths/methods)
  - meta-repo — `_db/migrations/directv_packages.sql`,
    `_scripts/import-directv-packages.js`, `_location_info/directv-lineup.json`,
    `_specs/*`
- [ ] Have DB access (the cloudsql-proxy / MySQL the backend uses).
- [ ] Note: `_location_info/` may be gitignored at the meta-repo root — the
      lineup JSON still needs to exist on whatever box runs the importer.

---

## Step 1 — Apply the migration (DB)

Run `_db/migrations/directv_packages.sql` against the production DB. It is
idempotent (seed guarded by `NOT EXISTS`, procs `DROP ... IF EXISTS`).

Seeds 7 commercial packages (existing NFL/MLB/NHL/NBA/Bally untouched):
COM Basic Plus, Business Select, Business Entertainment, Business Xtra,
Commercial Entertainment, Commercial Xtra, Sports Pack.

Creates procs: `saveProviderPackage`, `saveProviderPackageChannel`,
`saveProviderPackageChannelAllCities`, `deleteProviderPackageChannel`.

Verify:
```sql
SELECT id, name, active FROM provider_packages ORDER BY id;   -- expect 12 rows
SHOW PROCEDURE STATUS WHERE Db = DATABASE() AND Name LIKE 'saveProviderPackage%';
```

---

## Step 2 — Deploy the backend + open the gateway

New endpoints (in `packages.routes.js` / `providers.routes.js`):
- `POST/PUT /api/packages`
- `POST/PUT /api/providers/package/channels/:city/:provider`
- `POST /api/providers/package/channels/all/:provider`
- `POST /api/providers/package/channels/import`
- `DELETE /api/providers/package/channels/id/:id`

1. [ ] Deploy the backend image (GKE — see `cloud/`).
2. [ ] **Cloud Endpoints ESP:** the new paths/methods are ALREADY ADDED to
       `cloud/openapi-endpoints/tsr-backend-openapi.yaml` (operationIds:
       createTvProviderPackage, updateTvProviderPackage, addProviderPackageChannel,
       updateProviderPackageChannel, addProviderPackageChannelAllCities,
       importProviderPackageChannels, deleteProviderPackageChannel). You still
       must (a) redeploy the OpenAPI/service config to Cloud Endpoints, and
       (b) bump the ESP `--version` pin in `deploy-back-end.yaml` and roll the
       pod — otherwise the gateway serves the old config and the new paths 404
       "not defined by this API". This is a gateway concern, not the Node app.
       (See memory: backend-cloud-endpoints-esp-version-pin.)

Verify the gateway sees the routes (a GET still works pre-import):
```sh
curl -s https://api.thesportsremote.com/api/packages | jq .   # 12 packages
# write smoke test (creates + you can delete after):
curl -s -X POST https://api.thesportsremote.com/api/packages \
  -H 'Content-Type: application/json' -d '{"name":"__deploytest","active":1}'
# => {"success":true,"id":<n>}  (404 here = ESP not updated yet)
```

---

## Step 3 — Import the channel data

Loads `_location_info/directv-lineup.json` (904 commercial rows) via the bulk
endpoint, fanning national channels across every DirecTV city. Idempotent.

```sh
# dry run first (no writes):
node _scripts/import-directv-packages.js _location_info/directv-lineup.json --dry-run
# then for real:
node _scripts/import-directv-packages.js _location_info/directv-lineup.json
```
Expected tail: `Done: { rows: 904, upserted: 904, replicatedCities: <N*…>, errors: 0 }`.

Verify for a known DirecTV city (city name SPACE-STRIPPED in the URL):
```sh
curl -s "https://api.thesportsremote.com/api/providers/package/channels/DelMar/DirecTV" \
  | jq '[.[].package] | group_by(.) | map({(.[0]): length}) | add'
# ESPN(206) should be in Business/Commercial Entertainment + both Xtra; CNN(202) in all 6
```

---

## Step 4 — Deploy the PWA

The PWA filter was changed to many:many (a channel can be in several packages):
`packagesForChannel()` returns a Set; `package-access.js` shows a channel if the
venue subscribes to ANY package it airs on.

Also: the Location Settings package editor (`location-details.container.js`
`_currentPackages()`) now lists the FULL catalog (GET /packages) with the venue's
subscriptions pre-checked, instead of only the venue's existing rows — so the
newly-added DirecTV commercial packages appear and can be toggled. Saving uses
the pre-existing path unchanged (`buildLocationPutPayload` → `tvPackages` →
PUT /locations → `saveLocation`); role gating is unchanged (the editable toggle
is shown to admins; others see read-only chips).

1. [ ] Deploy the PWA (Docker → Pi, per pwa/CLAUDE.md).
2. [ ] In the location's settings, confirm the venue's actual subscribed packages
       are selected (`location_provider_packages`). The new packages now appear in
       that list; filtering is only "true" once a venue's real subscriptions are
       recorded. (Requires the catalog to include the new packages — i.e. the
       migration from Step 1 applied.)

Verify in the app: a game on a channel the venue doesn't carry shows the
"Requires …" treatment / is hidden by the unavailable filter; games on carried
channels show normally.

---

## Step 5 — Admin page (post-deploy check)

`admin/src/packages/packages-page.js`, nav item **Packages** (`/packages`).
After the admin app is deployed, exercise the write path end-to-end:
- [ ] Pick Provider=DirecTV, a City; package list shows per-city counts.
- [ ] Add a test channel to a package (single city), confirm it appears, remove it.
- [ ] Try "replicate to every DirecTV city" on a throwaway channel, then remove.

---

## Rollback

- **Channels:** delete the imported rows — `provider_package_channel` rows whose
  `city_provider_package_id` joins to the 7 new packages — or set them `active=0`.
- **Catalog:** set the 7 new `provider_packages` rows `active=0` (don't hard-
  delete if any `location_provider_packages` already reference them).
- **PWA:** the many:many change is backward-compatible with the old single-package
  data, so it can stay even if the new data is rolled back.
- **Backend/admin:** revert the submodule commits and redeploy.

---

## Open items / future

- Commercial PDF pages 4-9 (Spanish tiers, à-la-carte sports add-ons like NFL
  Sunday Ticket / MLB EI / NBA LP / NHL CI, international, premium, stream) are
  not mapped. The out-of-market ones already correspond to existing NFL/MLB/NHL/
  NBA packages.
- Re-import when DirecTV publishes a new lineup: re-download the commercial PDF
  to `_location_info/knotty-barrel-pq/`, re-run the extractor (scratch script was
  `/tmp/build_commercial.py`; PyMuPDF, dots are `•` glyphs at fixed column
  x-centers), regenerate `directv-lineup.json`, re-run Step 3.
- Possible admin enhancements: rename/deactivate a package, bulk "import from
  lineup file" button.
