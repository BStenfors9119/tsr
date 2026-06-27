# Receiver TLS cert pull — implementation spec

_Spec written 2026-06-16. Replaces hand-`scp`/image-baking of per-location certs:
receivers PULL their location's cert from the backend, so a generic image
auto-provisions TLS and renewals propagate hands-off. Builds on
`RECEIVER_TLS_PLAN` (Phase 2) + `RECEIVER_TLS_RUNBOOK`._

## Why (vs. baking the key into the image)

| | Bake into image/setup | **Pull from backend (this)** |
| --- | --- | --- |
| New card gets cert | yes | yes (first phone_home) |
| Cert rotation (~90-day LE) | **re-bake every image, every renewal** — stale cards ship | automatic — receiver re-pulls on change |
| Where the private key lives | every image file (laptops, backups, git) | only on provisioned Pis + HQ |
| # of images to manage | one per location, each with a secret | **one generic image** |

The key already lands on every receiver at a location (per-location wildcard), so
this doesn't widen the on-device blast radius — it just stops the key leaking into
loose image artifacts and removes the renewal treadmill.

## Architecture

Three moving parts; the design keeps the heavy bytes off the 1-min phone_home:

1. **HQ renews** the `*.<location>.r.sodapopsystems.com` cert (pfSense ACME, already
   in place) → **pushes** the new `fullchain` + `privkey` to the backend.
2. **Backend stores** it per location and advertises a **fingerprint** on phone_home;
   serves the full cert only on an authenticated, location-scoped fetch.
3. **Receiver** compares the advertised fingerprint to what it has; on a mismatch it
   pulls the full cert, writes it, and restarts to rebind `:443`.

> **Don't ship the cert+key on every phone_home** (every minute × every receiver =
> wasteful + exposes the key in every response). phone_home carries a tiny
> **fingerprint**; the full cert moves only when it actually changed.

---

## Part A — storage (HQ → backend)

`location_certs` table, one row per location:

```sql
CREATE TABLE `location_certs` (
  `location_id` int NOT NULL,
  `fullchain`   mediumtext NOT NULL,   -- leaf + LE intermediate, PEM
  `privkey`     mediumtext NOT NULL,   -- PEM private key
  `fingerprint` char(64)   NOT NULL,   -- sha256 of fullchain (the phone_home signal)
  `updated_on`  datetime DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (`location_id`)
) ENGINE=InnoDB;
```

> **Security note:** a private key in MySQL means **DB backups contain keys** — lock
> the table down (dedicated grants), and ideally move to **GCP Secret Manager** (the
> backend is on GKE/GCP already) as the hardened follow-up. The DB table is the
> path-of-least-resistance v1 consistent with the existing stored-proc stack; the
> blast radius is one venue's key regardless (per-location wildcard).

Procs: `upsertLocationCert(locationId, fullchain, privkey, fingerprint)` and
`getLocationCert(locationId)`.

## Part B — backend endpoints

1. **Ingest (HQ-only, renewal):**
   `POST /api/admin/locations/:locationId/cert` — body `{ fullchain, privkey }`.
   Authenticated as **HQ/admin** (NOT a receiver JWT — this writes keys). Computes
   `sha256(fullchain)`, calls `upsertLocationCert`. Called by the pfSense post-renewal
   action (Part D). Reuse the existing admin-JWT pattern from `client.routes.js`.

2. **Fingerprint on phone_home:** in `handlePhoneHomeResponse`
   (`locations.api.js`), include the location's current `certFingerprint` (from
   `getLocationCert`, or null if none). The receiver's `location_id` is already known
   from the decoded JWT / `sn` lookup — **only ever the receiver's own location.**

3. **Fetch (receiver, location-scoped):**
   `GET /api/locations/pi/cert` — auth = the **receiver JWT** (same as phone_home).
   Serves `{ fullchain, privkey, fingerprint }` for **the JWT's location only** —
   never accept a location_id param from the client, derive it from the token so a
   receiver can't pull another venue's key. Over the API's TLS, so the key is
   encrypted in transit.

## Part C — receiver

State: add `cert_fingerprint: String` to `[tsr_config]` in `config.toml` (the
fingerprint of the cert currently on disk; empty at first boot).

On each phone_home response (`process_phone_home_resp` / the device-field apply):
```
if resp.certFingerprint is non-empty AND != settings.tsr_config.cert_fingerprint:
    GET /api/locations/pi/cert  (reqwest, JWT auth, http_client w/ 15s timeout)
    verify sha256(fullchain) == resp.fingerprint   // integrity
    write TSR_TLS_CERT_PATH (fullchain.pem) + TSR_TLS_KEY_PATH (privkey.pem)
        - tsradmin-owned, key chmod 0600, write-temp-then-rename (atomic)
    settings.tsr_config.cert_fingerprint = fingerprint; persist config.toml
    sudo systemctl restart tsr        // TSR_SVC sudoers already allows this
```

- **Reload mechanism = restart.** actix binds the OpenSSL cert at `create_web_server`
  time, so the clean way to pick up a new cert is a `tsr` restart. It's cheap and safe
  now (bind-first startup + the self-recovery watchdogs). The scoped sudoers
  (`/etc/sudoers.d/010-tsr-runtime`, `TSR_SVC`) already permits `systemctl restart tsr`.
- **First boot:** no local cert → fingerprint empty → the **first phone_home** (≤60s
  after boot) pulls it and restarts → `:443` comes up. There's a brief HTTP-only
  window; fine (mobile uses `:80` anyway). *Optional:* have `firstrun.sh` pull the cert
  before first `tsr` start to close the window — not required for v1.
- **Atomic write + verify-before-apply** so a truncated download can't leave a broken
  cert serving (it'd just keep the old one and retry next tick).

This writes to the **same paths** the env already points at
(`/usr/local/etc/tsr/certs/...` via `TSR_TLS_CERT_PATH`/`KEY_PATH`), so it layers on
top of the current scp flow — no path changes.

## Part D — HQ renewal → backend (replaces per-Pi scp)

pfSense ACME renews `*.<location>.r…` on its schedule. Add a **post-renewal Action**
(the runbook already anticipated this) that POSTs the rendered `fullchain` + key to
the Part-B ingest endpoint over the public HTTPS API (outbound only — no inbound to
HQ), instead of scp-ing to each Pi. The script is **`_scripts/push-cert-to-tsr.sh`**
(POSIX `/bin/sh` for FreeBSD/pfSense; base64-encodes the PEM into the JSON body the
ingest endpoint expects). pfSense action command:
```
/root/push-cert-to-tsr.sh <locationId> /tmp/acme/<cert-name>
```
with the `CERT_INGEST_TOKEN` value in `/root/.tsr-cert-ingest-token` (chmod 600). One
push per location per renewal; every receiver there picks it up on its next
phone_home. (The script's header has the full pfSense setup steps.) **Alternative (future consolidation):** have the backend run the ACME
client (lego/certbot + Cloudflare DNS-01) itself and store directly — cuts pfSense out
of the cert path entirely. Keep pfSense-issues for v1 since it's working.

---

## Backward compatibility

- Old receivers ignore the extra `certFingerprint` field and never call the fetch
  endpoint — they keep serving whatever cert was `scp`'d to them. No regression.
- The mobile app is untouched (`:80` only; none of this is on its path).
- `scp`-at-provision still works as a manual override during rollout; the pull just
  overwrites the same files when HQ has a newer cert.

## Phased rollout

1. **Backend:** `location_certs` table + procs + ingest endpoint + fetch endpoint +
   `certFingerprint` in phone_home. (Seed the table for `blue-skinny` by POSTing the
   cert you already issued — proves the path end-to-end against the test receiver.)
2. **Receiver:** fingerprint-compare → fetch → atomic write → restart. Ship; the test
   unit pulls its cert on next phone_home with no scp.
3. **pfSense:** post-renewal Action → ingest endpoint (retire per-Pi scp).
4. **Later (hardening):** GCP Secret Manager for the key; optionally backend-issues-ACME.

## Open decisions

- **Key store:** MySQL `location_certs` (v1, consistent) vs GCP Secret Manager (safer;
  keys out of DB backups). Recommend v1 = table, flagged for Secret Manager.
- **Issuer:** keep pfSense ACME (push to backend) vs backend issues directly. Recommend
  keep pfSense for now.
- **First-boot window:** accept the ≤60s HTTP-only gap vs pull in `firstrun.sh`.
  Recommend accept for v1.

## Build / deploy notes

- Receiver = Rust change (new fetch + write + restart on phone_home) → rebuild/repackage
  per the usual cross-compile flow; **Bryan builds** (host is cross-compile-only).
- Backend = Node + DB migration (table/procs in `_db/migrations/`, endpoints in
  `locations.routes.js`/`.api.js` + an admin route). Deploy ordering: backend + table
  first (so the fingerprint/fetch exist), then receiver — but it's tolerant either way
  (receiver no-ops when `certFingerprint` is absent/null).
