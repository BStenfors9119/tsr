# Plan: getting the HTTPS PWA to control receivers (FCM now, receiver-HTTPS next)

> Status: agreed direction, not yet built. Written up after a long on-site debug
> session so the reasoning isn't lost. Read top to bottom; each section says
> *why* before *how*.

## The core problem (one sentence)

The PWA is served over **HTTPS** (`https://tsr.sodapopsystems.com`), each receiver
serves only **HTTP** on a private `10.16.x` LAN, and **browsers refuse to let an
HTTPS page make a plain `http://` request** ("mixed content") — so the phone, even
when it's sitting on the same Wi-Fi as the receiver and *could* reach it, is
blocked by the browser before the request ever leaves the device.

This is a **browser security rule, not a network problem.** That's the whole knot.

### Why the obvious fixes don't work
- **Phone calls receiver directly** → blocked, mixed content (HTTPS page → HTTP).
- **Reverse proxy on the PWA server at HQ** → the proxy makes the call *from HQ*,
  which has no route to a private `10.16.x` site IP → times out (504).
- **Adding the PWA origin to the receiver's CORS** → irrelevant while the receiver
  is HTTP: the browser kills the request as mixed content *before* CORS is checked.
- **Why channel-change "works" today** → it isn't reaching the receiver directly
  either; it silently falls back to the cloud→FCM path. The other actions have no
  fallback, so they just fail at the mixed-content wall.

## The decision

Two transports, used for what each is good at:

1. **FCM relay (build first)** — PWA → cloud backend → FCM push → receiver runs it
   locally. Works **anywhere** (on-site *and* remote), because it never dials the
   receiver's private IP — the push reaches the Pi. This is the only thing that
   works when the operator is *off* the venue LAN.
2. **Receiver HTTPS (build second)** — give receivers real TLS so the phone, *when
   on the site LAN*, can call them directly: fast (~tens of ms vs FCM's 0.5–3s),
   full request/response (so `record` keeps its probe result). No new hardware.

The PWA tries direct-HTTPS first, falls back to FCM — exactly the pattern
`channel-change.service.js` already uses.

## Phase 1 — FCM for all actions

> **Status: implemented (receiver + backend).** PWA wiring — call the new
> `/cloud` endpoints as the LAN-first fallback, and poll for the record result —
> is the only remaining piece. Specifics under "Phase 1 — as built" below.

Today only `change_channel` (+ logging/debug) goes over FCM. Extend it to
power / source / record / command / reset.

- **Backend:** add `…/pi/:piId/<action>/cloud` endpoints that publish a data-only
  FCM message to topic `pi_command.<piId>` (mirror the existing `channel/cloud`).
- **Receiver:** add handlers in `src/cloud_commands/` for each new `setting`.
- **The `record` wrinkle:** FCM is fire-and-forget, but `record` returns a result
  (`success` / `input_switch` / `power_on` / `message`). A push gives no response
  channel. So the receiver must **report the result back** — simplest is to stash
  it and return it on the next `phone_home`, and have the PWA poll/refresh. Decide
  this explicitly; otherwise `record`-over-FCM only ever says "sent."

### Phase 1 — as built

- **Backend** (`backend/app/locations/locations.routes.js`): added
  `…/pi/:piId/{power,source,record,reset}/cloud` POST routes, all via a shared
  `publishPiCommand()` helper that mirrors the `channel/cloud` message shape
  (data-only, `apns content-available`, topic `pi_command.<piId>`). `command`
  intentionally has no route — it's folded into `change_channel` as the `code`.
- **Receiver** (`receiver/src/cloud_commands/mod.rs`): `handle_message` now
  dispatches `setting` ∈ `power` (`code`+`tvPower` → `Device::send_power_signal`),
  `source` (`command` → `Device::change_tv_input_source`), `record`
  (`cec::record_controls`), `reset` (`TSR::reset_tsr`). Each mirrors its LAN
  handler exactly.
- **Record-result decision (settled):** the receiver stashes the `RecordResult`
  to `record_result.json` (`TSR::stash_record_result`) and returns it on the next
  `phone_home` as `recordResult`, clearing it once the POST is acknowledged. The
  backend persists it best-effort via `logPiRecordResult` →
  `logLocationPiRecordResult(sn, resultJson)` stored proc. **PWA still needs to
  poll** a "latest record result for this pi" read path (not built).
- **Works before the DB proc exists:** the `logLocationPiRecordResult` /
  `logLocationPiMaintenance` calls are best-effort and never block `phoneHome`;
  receiver actions and the FCM relays function without them.

## Phase 2 — Receiver HTTPS, done so no phone ever sees a cert warning

The trap to avoid: self-signed / internal-CA / cert-for-raw-IP all make the
phone's browser throw a full-page security warning unless that phone trusts your
root. Public CAs won't issue for private IPs. If venue clients use their own
phones, that's a non-starter. So:

**Address receivers by NAME, with publicly-trusted per-location wildcard certs.**

- **Naming:** `<receiver>.<location>.r.sodapopsystems.com`
  (e.g. `bar1.locationB.r.sodapopsystems.com`). Build the labels from **stable IDs
  or slugs**, not display names, so renaming a venue doesn't churn DNS/certs. (The
  receiver already renames its hostname to `<location>-<device>` in `tsr/mod.rs`.)
- **Cert per location:** `*.locationB.r.sodapopsystems.com`, issued from
  **Let's Encrypt via Cloudflare DNS-01** (works because `sodapopsystems.com`'s DNS
  is on Cloudflare; no per-receiver issuance). **A wildcard covers only one label**,
  which is exactly why the location goes in the name and the wildcard sits at the
  location level.
  - *Why per-location, not one global wildcard:* the same private key lives on
    every Pi that shares a cert. Per-location means a compromised receiver can only
    impersonate *its own venue's* receivers — blast radius contained to the natural
    admin boundary, and you can rotate/revoke one site without touching others.
  - **⚠ Use Let's Encrypt, NOT Cloudflare Origin CA.** Origin CA certs are only
    trusted when traffic passes *through* Cloudflare's proxy. The phone connects
    **directly** to the receiver's LAN IP (via pfSense split-DNS), bypassing
    Cloudflare, so an Origin cert would throw a browser warning. Cloudflare's role
    here is only the **DNS-01 challenge provider**, not the issuer.
- **Split-DNS — keep public and private DNS separate:**
  - **Public (Cloudflare):** only the ACME validation records. The DNS-01 client
    creates `_acme-challenge.<location>.r.sodapopsystems.com` TXT records via the
    Cloudflare API, then removes them. **Do NOT put the receivers' private
    `10.16.x` A records in Cloudflare** — that would leak internal addressing and
    wouldn't work anyway (IPs are private and overlap across sites).
  - **Private (pfSense DNS Resolver / Unbound, per site):** add host overrides
    mapping `bar1.locationB.r… → 10.16.7.51` *locally* at each site. The phone
    resolves the name to the on-LAN IP, connects over the LAN, and the public
    Let's Encrypt cert validates with no warning and no root install. Location-scoped
    names mean overlapping `10.16.x` IPs across venues never collide.
- **Cert delivery + renewal, automated:** run one central ACME client at HQ
  (`acme.sh`, `certbot`, or `lego` — all have Cloudflare DNS plugins) with a
  **scoped Cloudflare API token** (Zone → DNS → Edit, limited to the
  `sodapopsystems.com` zone). It renews each `*.<location>.r…` every ~90 days.
  Receivers **pull their location's cert on `phone_home`** (the backend knows each
  receiver's `location_id` and serves the right one). No hand-touching Pis, and the
  Cloudflare token never leaves HQ.
- **Receiver serves TLS:** actix already has OpenSSL vendored; bind TLS on :443
  (or alongside :80 during migration).
- **CORS finally matters here:** HTTPS-page → HTTPS-receiver is a real cross-origin
  request, so the preflight runs — *this* is where adding `tsr.sodapopsystems.com`
  to `is_allowed_origin` (`receiver/src/main.rs`) is required.
- **PWA addressing changes** from the receiver's IP to its
  `<receiver>.<location>.r.sodapopsystems.com` name (the `url` column / how
  `receiverUrl()` builds the target).

## Backward compatibility — the deployed React Native mobile app (hard requirement)

Phase 2 must not break clients who stay on the mobile app. It won't, if HTTPS is
**added, not substituted**:

- **Receiver keeps listening on `:80` (HTTP) alongside the new `:443` (HTTPS).**
  actix binds both; they're independent listeners. Mobile keeps doing exactly what
  it does today — `http://<ip>/api/...`, native HTTP, no CORS, port 80 — untouched.
- **Do NOT repurpose the `url` (IP) column for the new TLS name.** Mobile reads
  `url` and expects the **IP**. Add a *separate* field (e.g. `tls_host`) for the
  PWA's `<receiver>.<location>.r.sodapopsystems.com` name and leave `url` = IP.
  Then mobile uses `url`/IP/HTTP unchanged; PWA uses `tls_host`/name/HTTPS.
- **The one thing that breaks mobile:** disabling HTTP on `:80` to force
  HTTPS-only. Don't, while any mobile client is in the field. Treat `:80` as
  supported-legacy until/unless the mobile app is also migrated to HTTPS (optional).
- **No-ops for mobile:** the `is_allowed_origin` CORS change (mobile sends no
  preflight) and all the cert/split-DNS machinery (browser-only) are invisible to
  the native app.

### Verified against the deployed mobile code (`tsr-mobile/app/tsr.actions.js`)

Every receiver LAN call hardcodes plaintext HTTP, default port 80, and the raw
`url` field (the IP):

```
http://${controller.url}/api/power     (2052, 2071, 2088, 2104)
http://${controller.url}/api/system/reset (2119, via axios.get)
http://${controller.url}/api/channel   (2172, 2209)
http://${controller.url}/api/command   (2280, 2321)
http://${controller.url}/api/source    (2941)
http://${controller.url}/api/open/beam/${beam_player} (2248, 2260)
```

So the app *cannot* attempt TLS (hardcoded `http://`), can't collide with `:443`
(no port → 80), and depends on `url` being the IP. The two guardrails above are
therefore provably sufficient for HTTPS coexistence.

**Auth caveat (separate from Phase 2, but a real compat risk):** these calls are
bare — `axios.post(url, {body})` / `axios.get(url)` with **no `Authorization`
header**. So if the receiver's `lan_auth` switch ever *requires* auth on the
**client-command** endpoints (`power`/`channel`/`command`/`source`/`system/reset`/
`open/beam`), the deployed mobile app gets 401'd and breaks. Keep those endpoints
in the unauthenticated class until/unless the mobile app is updated to send a
token. Gating the *ops* endpoints (logs/system/logging/tv-record) is safe — mobile
doesn't call them for normal control.

Result: a client on the mobile app keeps working with zero app changes and zero
UX change; PWA users get the secure path; both hit the same receiver.

## Open questions to settle before Phase 2

- **Who holds the phones — company operators or venue clients?**
  - Company-controlled phones → you *could* take the simpler internal-CA-by-IP
    route (install your root once per phone, keep raw-IP addressing, skip split-DNS).
  - Venue/client phones → must be publicly-trusted wildcard + names (above),
    because you can't install roots on their devices.
- ~~Where does DNS for `sodapopsystems.com` live, and does it support ACME
  DNS-01?~~ **Resolved: Cloudflare** — first-class DNS-01 support via the
  `acme.sh`/`certbot`/`lego` Cloudflare plugins and a scoped API token.
- Naming source of truth: location ID vs a slug; who assigns receiver labels.
- pfSense at the *sites* vs HQ: confirm each venue's pfSense runs the DNS Resolver
  (Unbound) so the per-site host overrides (`bar1.locationB.r… → 10.16.x`) can live
  there. (HQ pfSense isn't in the receiver path; the ACME client just needs to
  reach the Cloudflare API from HQ.)

## What is already done (this session, PWA only)
- `receiver-url.js` — `/r/` proxy on HTTPS, direct on HTTP, with host
  normalization (this is the interim transport; superseded by the above).
- `receivers.service.js` — `describeReceiverError` + record timeout bumped to 60s.
- `nginx.conf` — proxy_read_timeout raised to 90s for the slow CEC probe.
- No receiver code was changed; nothing to rebuild yet.
