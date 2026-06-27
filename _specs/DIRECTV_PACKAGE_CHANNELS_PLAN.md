# DirecTV package → channel mapping (true package filtering)

**Goal:** log every DirecTV package and the channels it carries so a location only
sees games on channels its subscribed packages actually include. Today only 5
packages exist (NFL/MLB/NHL/NBA/Bally Sports) and they're all premium sports
out-of-market ranges; the general tiers (ESPN 206, FS1, TNT, TBS…) are unmapped,
so those games are treated `basic` and shown to everyone.

## Data model (no app changes needed)

Three existing tables drive everything (`_db/tsr_schema.sql`):

- `provider_packages` (id, name, active) — the catalog.
- `city_provider_package` (city_cable_network_id, provider_package_id, active).
- `provider_package_channel` (channel, city_provider_package_id, active).

The listings pipeline (`backend/app/listings/listings.api.js`) tags each game's
`package` by matching its channel against `getProviderPackageChannels()`; the PWA
(`src/location/packages-store.js` → `package-access.js`) reads
`GET /providers/package/channels/:city/:provider` and matches it against the
location's subscriptions (`location_provider_packages`). So **populating the three
tables makes filtering "true" with zero app/filter changes.**

`(city, provider) → city_cable_network_id` resolves via `tbl_city_cable_networks`
JOIN `tbl_cities` (name) JOIN `tbl_cable_networks` (name), mirroring the live
`saveLocation` proc. Pass the SPACED city name ('Del Mar').

## Decisions

1. **Replicate national-tier channels per city** — keep the city-scoped schema;
   `saveProviderPackageChannelAllCities` fans a channel out to every city of the
   provider. RSNs stay city-specific.
2. **Tiers are cumulative** (Entertainment ⊂ Choice ⊂ Ultimate ⊂ Premier) but the
   filter matches a single package, so each channel is expanded into every tier
   that carries it during normalization.
3. **Package names = DIRECTV FOR BUSINESS commercial packages**, verbatim from
   the commercial lineup PDF: **COM Basic Plus, Business Select, Business
   Entertainment, Business Xtra, Commercial Entertainment, Commercial Xtra** +
   **Sports Pack**. (An earlier pass used the residential Signature tiers
   Entertainment/Choice/Ultimate/Premier — DROPPED at the user's direction; bars
   carry commercial packages, and the commercial grid carries different channel
   sets.) The existing NFL/MLB/NHL/NBA/Bally Sports packages are unchanged.

4. **Membership is EXPLICIT per package** in the commercial grid (a channel is
   marked in each package that carries it — not cumulative tiers), so the
   importer loads exactly the marked (channel, package) pairs — no expansion.

5. **Channels are many:many with packages.** The PWA's old 1:1 channel→package
   map could not represent this, so it was changed to channel→Set with an
   intersection check (a location can show a channel if it subscribes to ANY
   package the channel airs on). This corrects an earlier assumption that NO app
   change was needed — the data model needed no change, but the PWA filter did.

## Status

Built:
- **Channel data extracted** from the commercial PDF
  `_location_info/knotty-barrel-pq/5120300-Commercial-Satellite-and-Stream-Channel-Lineup.pdf`
  (pages 1-3, English commercial grid) via PyMuPDF — package dots are `•` glyphs
  at fixed column x-centers (left ≈198/216/233/250/267/285, right +297), mapped
  to package by x and channel by y. Sports Pack bundle channel numbers come from
  the Sports Pack sheet. Result: `_location_info/directv-lineup.json` — **904
  rows** (COM Basic Plus 77, Business Select 118, Business Entertainment 140,
  Business Xtra 186, Commercial Entertainment 136, Commercial Xtra 223, Sports
  Pack 24), all national (no city ⇒ replicate to every DirecTV city). The
  residential ACQ PDF was deleted; the Spanish (pp.4), commercial Sports/Intl/
  Premium/Stream pages (pp.5-9) are not yet mapped. Extractor scratch script was
  `/tmp/build_commercial.py` (not committed; re-derive from the PDF if needed).
  Verified samples: CNN 202 → all 6; ESPN 206 → Business/Commercial Entertainment
  + both Xtra; NFL Network 212 → both Xtra only.
- **PWA filter corrected** for many:many: `packages-store.js`
  `packagesForChannel()` (channel→Set), `package-access.js` intersection logic.
- `_db/migrations/directv_packages.sql` — catalog seed + procs
  `saveProviderPackage`, `saveProviderPackageChannel`,
  `saveProviderPackageChannelAllCities`, `deleteProviderPackageChannel`
  (idempotent, p_*-prefixed).
- Backend write endpoints:
  - `POST/PUT /packages` (catalog)
  - `POST/PUT /providers/package/channels/:city/:provider`
  - `POST /providers/package/channels/all/:provider` (replicate)
  - `POST /providers/package/channels/import` (bulk; rows without a city replicate)
  - `DELETE /providers/package/channels/id/:id`
- `_scripts/import-directv-packages.js` — loads a normalized lineup file via the
  bulk endpoint (Node 18+, no deps).
- **Admin UI (#3):** `admin/src/packages/packages-page.js` — pick provider+city,
  list catalog packages with per-city channel counts, add packages, add/remove
  channels (single city or replicate-to-all-cities), backed by the new write
  endpoints. Wired into `app.js` (import + `/packages` route + render branch +
  getActiveRoute) and `side-nav.js` (nav item). `npx vite build` passes.

Remaining:
- **Deploy + load:** (1) apply `directv_packages.sql` to the DB; (2) deploy the
  backend — the new endpoints go through Cloud Endpoints ESP, so they 404 until
  the openapi spec is redeployed AND the ESP `--version` pin is bumped (prior
  sessions); (3) run `node _scripts/import-directv-packages.js
  _location_info/directv-lineup.json` to populate the channels (904 rows fanned
  across every DirecTV city). Backend can't be tested without a deploy (PWA/
  scripts hit prod). Re-running the import is idempotent.

## Normalized lineup file format

```json
{
  "provider": "DirecTV",
  "rows": [
    { "package": "Entertainment", "channel": 206 },
    { "package": "Choice",        "channel": 207 },
    { "package": "Sports Pack", "channel": 684, "city": "Del Mar" }
  ]
}
```
Rows without a `city` replicate to every city of the provider; rows with a `city`
(SPACED name) load that city only (use for RSNs).
