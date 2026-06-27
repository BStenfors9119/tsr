# Per-location receiver-HTTPS runbook

> Repeatable checklist for giving a location's receivers publicly-trusted TLS so
> the HTTPS PWA can call them directly over the venue LAN with **no cert warning
> and no root install on any phone**. Run it once per location.
>
> Background / why each choice: see `RECEIVER_TLS_PLAN.md` (Phase 2). This file
> is the do-it steps only. Worked example uses location label `blue-skinny`,
> receiver `bar1` — substitute your real values.

## Naming scheme (decide once per location)

```
Wildcard cert:     *.<location>.r.sodapopsystems.com
Receiver hostname: <receiver>.<location>.r.sodapopsystems.com

Example:
  *.blue-skinny.r.sodapopsystems.com          (one cert, all receivers at the site)
  bar1.blue-skinny.r.sodapopsystems.com        (the bar1 receiver)
```

Read right-to-left: `bar1` in `blue-skinny`'s `r`(eceivers) branch of
`sodapopsystems.com`. The wildcard covers exactly one label, so the location
sits at its own level and one cert covers every receiver added there later — no
re-issuance when you add `bar2`.

- `<location>` = a **stable slug** (or location id), not the display name, so
  renaming a venue doesn't churn DNS/certs. Hyphens are fine; no leading/trailing
  hyphen. (`blue-skinny` is a valid label as-is.)
- `.r.` is just a namespace label for "receivers" — keeps receiver hostnames out
  of your real public namespace (`www`, `api`, …). Not a delegation, costs
  nothing. Drop it if you want; the flow is identical.

---

## Step 1 — Cloudflare API token (one-time; reused for every location)

No DNS records are created in Cloudflare. The token only answers the ACME
DNS-01 challenge.

1. Cloudflare → **My Profile → API Tokens → Create Token → Create Custom Token**.
2. Permissions: **Zone → DNS → Edit** *and* **Zone → Zone → Read**.
3. Zone Resources: **Include → Specific zone → `sodapopsystems.com`**.
4. Create, copy the token. Also note your **Account ID** (zone overview sidebar).

Scoped to one zone, lives only at HQ, never on a Pi.

---

## Step 2 — Issue the Let's Encrypt wildcard (DNS-01, from HQ)

Wildcards are only issuable via DNS-01 (that's why we don't try HTTP-01 against
a private IP). Either of two issuers — pick by where you are in the rollout:

| Use this | When | Why |
| --- | --- | --- |
| **Laptop script** (`_scripts/acme.sh`) | local dry-runs / first ironing-out | fast, no infra; you scp out manually anyway |
| **HQ pfSense ACME package** | real/beta sites | always-on, so the ~60-day renewals actually fire (a laptop that's off won't renew) |

Both are front-ends to the **same** ACME flow (same Let's Encrypt, same Cloudflare
DNS-01, same wildcard). Use one, not both, per location.

> **⚠ Iterate on Let's Encrypt STAGING first.** While debugging the plumbing
> (DNS-01, export, scp, actix bind) issue against staging — production caps you at
> ~50 certs/domain/week and only **5 duplicate certs/week** for the same name set,
> and re-issuing while fiddling will lock you out. Staging certs are signed by an
> **untrusted** root, so the phone *will* warn — staging proves the flow works, not
> the no-warning property. Flip to production only for the final phone test (Step 4).
> Script: `--server letsencrypt_test`. pfSense: set the Acme **Account** to Staging.

### Option A — laptop script (local / dry-run)

`_scripts/acme.sh` is the parameterized version of the commands below — pass the
location slug; Cloudflare creds come from `-t`/`-a` or `CF_Token`/`CF_Account_ID`:

```bash
export CF_Token="<scoped token from Step 1>"
export CF_Account_ID="<cloudflare account id>"
./_scripts/acme.sh -l blue-skinny          # issues *.blue-skinny.r.sodapopsystems.com
# add --server letsencrypt_test inside the script's --issue line while testing
```

It issues the wildcard, installs `fullchain.pem` + `privkey.pem` to
`/etc/tsr-certs/<slug>/` (use `--cert-dir ~/tsr-certs` to skip sudo on the laptop),
`chmod 600`s the key, and prints the scp line. acme.sh creates
`_acme-challenge.blue-skinny.r.sodapopsystems.com` TXT via the Cloudflare API,
waits, deletes it, and installs its own renewal cron (only fires when the laptop
is on — hence pfSense for real sites).

### Option B — HQ pfSense ACME package (real sites)

The package is already installed (it backs HAProxy). Add an **Acme Certificate**
for `*.<location>.r.sodapopsystems.com`, method **DNS-cloudflare**, with the
Step-1 token, then **Issue/Renew**. pfSense auto-renews on its always-on schedule.

**Grabbing the cert + key off pfSense** — there is **no one-time download dialog**;
the issued cert + key are imported into the Certificate Manager and stay there,
re-exportable any time:

- **System → Cert. Manager → Certificates** → find the `*.<location>.r…` row →
  **Export key** = your `privkey.pem`, **Export certificate** = the leaf
  (ignore **Export P12** — actix wants PEM).
- **⚠ Get the FULL chain, not just the leaf.** actix needs leaf + LE intermediate
  so phones can build trust. Either export the intermediate from **Cert. Manager →
  CAs** and `cat leaf.crt intermediate.crt > fullchain.pem`, **or** shell into
  pfSense and grab the already-assembled `fullchain.cer` from `/tmp/acme/<cert-name>/`.
- *Later automation:* a post-renewal **Action** on the cert can scp the freshly
  rendered `fullchain.cer` + key out to each Pi over WireGuard — hands-off renew +
  delivery. Not needed for the demo (manual export is fine).

### Common to both

- **⚠ Use Let's Encrypt, NOT Cloudflare Origin CA.** The phone hits the Pi's LAN
  IP directly (bypassing Cloudflare's proxy), so an Origin cert would warn.
- If issuance fails with a CAA error, check `sodapopsystems.com`'s CAA record
  permits `letsencrypt.org` (most likely there is none).
- One wildcard covers **every** receiver at the location — `fullchain.pem` +
  `privkey.pem` (BOTH; the Pi is the TLS server and needs the private key) get scp'd
  to each Pi. Shared key = blast radius is the one venue, the deliberate tradeoff.

---

## Step 3 — Resolve the receiver name to its LAN IP (UniFi at sites, pfSense at HQ)

The receiver name must resolve to the receiver's **local** IP, and that record must
NOT exist in Cloudflare. It lives only on the box that serves DNS to the venue
Wi-Fi. **There is one HQ pfSense (WireGuard hub); the sites are UniFi spokes**, so
where this record goes depends on where you are:

| Where | DNS box | Add the record here |
| --- | --- | --- |
| **Real/beta site** | the site's **UDR7 / UniFi Gateway Ultra** | UniFi **Local DNS Records** |
| **HQ local dry-run** | the **HQ pfSense** | DNS Resolver (Unbound) **Host Override** |

### At a site — UniFi Local DNS

1. Give the receiver a **fixed IP** (DHCP reservation or static) so the record
   can't go stale.
2. UniFi Network → **Settings → Local DNS Records → Create**:
   - **Record:** `bar1.blue-skinny.r.sodapopsystems.com`
   - **IP:** `<receiver LAN IP>` (e.g. `10.16.x.x`)
   - (one record per receiver at the site)
3. Ensure the gateway is the **DNS server handed out by DHCP** for that Wi-Fi, and
   that the phone's VLAN is **allowed to reach the receiver's VLAN on :443**
   (receivers are often band/VLAN-segregated — add an inter-VLAN allow or put the
   demo phone on the receiver VLAN).

### At HQ for the dry-run — pfSense Unbound

1. **Services → DNS Resolver (Unbound)** → ensure **Enabled**.
2. **Host Overrides → Add:** Host `bar1`, Domain `blue-skinny.r.sodapopsystems.com`,
   IP `<receiver LAN IP>`. Save → Apply.
3. **Services → DHCP Server (LAN):** confirm clients receive pfSense as their DNS.

Gotchas (both):
- **Don't route site DNS back to HQ pfSense over WireGuard.** It works but every
  lookup round-trips the tunnel, so a dropped tunnel kills control of a receiver
  three feet away. Keep resolution **local** to the site (UniFi) — tunnel-independent.
- **DNS Rebinding protection does NOT block this** — local authoritative records
  bypass the public-name→private-IP rebind filter. No special config.
- **Private DNS / DoH on the phone bypasses local DNS** (iOS Private Relay, Android
  Private DNS, manual 1.1.1.1/8.8.8.8) and will fail to resolve. Turn it off for
  the venue Wi-Fi on the demo phone.

---

## Step 4 — Validate the cert + DNS chain BEFORE touching receiver code

Prove infra independent of the Rust. On the box at the override IP, run a
throwaway TLS server with the real cert:

```bash
# on the receiver / a LAN box at bar1's IP, port 443
sudo openssl s_server -accept 443 \
  -cert /etc/tsr-certs/blue-skinny/fullchain.pem \
  -key  /etc/tsr-certs/blue-skinny/privkey.pem -www
```

From a phone **on the venue Wi-Fi**, browse to
`https://bar1.blue-skinny.r.sodapopsystems.com/`.

**Green =** page loads, **no cert warning**, padlock valid. That confirms
Cloudflare issued correctly, pfSense resolves the name to the LAN IP, and the
public cert validates over the LAN with no root install.

---

## Step 5 — Receiver code  — DONE (2026-06-15), pending build/deploy

Implemented in `receiver/src/main.rs` + `Cargo.toml` (see `RECEIVER_TLS_PLAN`
Phase 2 / `RECEIVER_SELF_RECOVERY_PLAN` is a separate change):

- actix binds `:443` **alongside** `:80` via OpenSSL (`bind_openssl`; `actix-web`
  gained `features = ["openssl"]`, reusing the already-vendored `openssl` crate —
  chosen over rustls to avoid the ring-vs-aws-lc-rs CryptoProvider tangle).
- `tsr.sodapopsystems.com` added to `is_allowed_origin`.
- **`:80` is untouched** and TLS is **optional**: missing/unloadable cert → logs
  and serves HTTP-only, and a `:443` bind failure rebuilds a `:80`-only server, so
  the mobile app's `http://<ip>/api/...` path is never held hostage to a cert.

### Where the cert/key go on the Pi

Baked into the package `.env` (`/usr/local/etc/tsr/.env`):

```
TSR_TLS_CERT_PATH=/usr/local/etc/tsr/certs/fullchain.pem
TSR_TLS_KEY_PATH=/usr/local/etc/tsr/certs/privkey.pem
```

That tree is **`tsradmin`-owned** (`chown -R tsradmin:tsradmin /usr/local/etc/tsr`
in postinst), and the receiver runs as `tsradmin` — so the key is readable and the
copy needs **no sudo**. Deploy sudo-free, `scp -r` creates the subdir:

```bash
# local ./certs/ must contain fullchain.pem + privkey.pem (see naming note below)
sshpass -p "$PW" scp -r certs tsradmin@$PI:/usr/local/etc/tsr/
```

(Override `TSR_TLS_CERT_PATH`/`TSR_TLS_KEY_PATH` if you ever want a different path.)

### ⚠ pfSense exports are `<name>.crt` + `<name>.key` — rename + full-chain

The pfSense Cert. Manager exports a `<name>.crt` and `<name>.key`. The receiver
expects `fullchain.pem` + `privkey.pem` at the paths above, so:

```bash
mkdir -p certs
cp <name>.key certs/privkey.pem          # the key, just renamed
```

**The `.key` is fine as-is, but the exported `.crt` is the LEAF ONLY** — "Export
certificate" does not include the LE intermediate, and a phone needs the chain to
build trust. So `certs/fullchain.pem` must be **leaf + intermediate**, not the bare
`.crt`. Either:

```bash
# A) concatenate the exported leaf with the LE intermediate (from Cert.Manager → CAs)
cat <name>.crt intermediate.crt > certs/fullchain.pem
# B) or grab the already-assembled chain off pfSense
#    scp pfsense:/tmp/acme/<cert-name>/fullchain.cer  certs/fullchain.pem
```

A bare-leaf `fullchain.pem` may load fine on the Pi but throw an incomplete-chain
warning on some phones — exactly the failure this whole runbook exists to avoid.

### Still TODO (backend + PWA, not receiver)

- Add a separate `tls_host` column for the PWA's `<receiver>.<location>.r…` name;
  do NOT repurpose the `url` (IP) column the mobile app depends on.
- PWA: try the `tls_host` HTTPS name first, fall back to FCM relay.

## Notes / known limits for the demo

- Cert is **hand-copied** to the Pi for now (scp). The plan's "receiver pulls its
  cert on phone_home" is later automation — manual is fine for HQ + beta demos.
- Per location you repeat **Steps 2–3** with that site's own slug: issue the
  wildcard (pfSense ACME) and add the name→IP record on that site's **UniFi
  gateway**. **Step 1's token is reused** across all locations.
- **Topology:** one HQ pfSense (WireGuard hub + ACME issuer); sites are UniFi
  spokes (UDR7 / Gateway Ultra) that own their own local DNS. The original
  "pfSense Unbound per site" assumption was wrong — only HQ has a pfSense.
- WoL / split-DNS only work when the phone is on the same VLAN as the receiver.
