# Post-rpi-imager provisioning checklist

Interim path for standing up a TSR receiver when using the **official Raspberry Pi
Imager** instead of `new-tsr-receiver.sh`. rpi-imager only flashes plain Raspberry
Pi OS — it does **not** install/register `tsr` — so these steps do by hand what the
custom flasher's `firstrun.sh` does automatically (apt repo → `apt install tsr` →
pin `location_id` → re-register).

> Replace `<LOCATION_ID>`, `<HOSTNAME>`, `<SSID>`, `<WIFI_PASS>`, `<SSH_PASS>` with
> real values. Mirrors `receiver/_tooling/first-run/firstrun.sh`.

---

## Step 0 — Verify the microSD card BEFORE imaging (`f3probe`)

Catches worn / counterfeit / DOA cards up front instead of mid-image or in a venue.
**Destructive** (wipes the card — fine, you're about to image it).

```bash
# Identify the card device FIRST — do NOT guess. Confirm size + that it's removable.
lsblk -o NAME,SIZE,TYPE,TRAN,RM,MODEL          # the card = TRAN usb, RM 1

# Probe it (replace sdX with the card — NOT a system disk):
sudo f3probe --destructive --time-ops /dev/sdX
```
- **Pass** = reports the correct usable capacity + steady read/write speeds → image it.
- **Fail** = truncated capacity, errors, or collapsing speed → toss it, grab another.

(`f3` on Fedora Silverblue: install in a `toolbox`, or `sudo rpm-ostree install f3`.)

---

## Step 1 — Flash with Raspberry Pi Imager

1. Choose OS: **Raspberry Pi OS Lite (Bookworm), 32-bit** — *not* Trixie (the `tsr`
   .deb is glibc-2.36 / Bookworm; Trixie breaks it). 32-bit (armhf) for Zero/Zero 2 W.
2. Open **OS Customization** (gear icon / `Ctrl+Shift+X`) and set:
   - **Hostname:** `<HOSTNAME>` (e.g. `new-psm-tsr-receiver`)
   - **Enable SSH** → password (or your key)
   - **Username:** `tsradmin`  **Password:** `<SSH_PASS>`
   - **Wi-Fi:** SSID `<SSID>`, password `<WIFI_PASS>`, **country US** (Zero/Zero 2 W
     onboard radio is **2.4 GHz only** — the first-boot SSID must be 2.4 GHz)
   - **Locale / timezone** set correctly
3. Write + let it **verify** (verify hang/fail = bad card or flaky USB path — re-probe).

---

## Step 2 — Boot and SSH in

Insert the card, power the Pi, wait ~1–2 min for it to join Wi-Fi.

```bash
ssh tsradmin@<HOSTNAME>.local        # or ssh tsradmin@<pi-ip>
```

---

## Step 3 — Make sure the clock is synced (RTC-less Pi gotcha)

A Zero/Zero 2 W with a clock stuck in the past makes apt reject every repo
("Release file is not valid yet") and HTTPS certs look "not yet valid" → `tsr`
install fails. Confirm before installing:

```bash
sudo timedatectl set-ntp true
timedatectl show -p NTPSynchronized --value      # want: yes
date -u                                           # sanity-check it's "now"
```

---

## Step 4–6 — Provision `tsr` (paste as one block, as root)

```bash
sudo -i bash <<'PROVISION'
set -e
LOCATION_ID="<LOCATION_ID>"          # <-- set this (e.g. 17)
ARCH="$(dpkg --print-architecture)"
VPN_APT_URL="10.24.3.46:1063"        # LAN/VPN mirror (used when on the VPN)
PUBLIC_APT_URL="apt.sodapopsystems.com"   # public mirror (venue fallback)

# --- SodaPop apt repo (two mirrors; apt uses whichever is reachable) ---
echo "Acquire::By-Hash=yes;" > /etc/apt/apt.conf.d/99acquire-by-hash
{
  echo "deb [arch=${ARCH} signed-by=/etc/apt/trusted.gpg] http://${VPN_APT_URL}/apt-repo stable main"
  echo "deb [arch=${ARCH} signed-by=/etc/apt/trusted.gpg] https://${PUBLIC_APT_URL}/apt-repo stable main"
} > /etc/apt/sources.list.d/sp.list
wget --no-check-certificate -qO - "http://${VPN_APT_URL}/apt-repo/pubkey.gpg" 2>/dev/null | apt-key add - 2>/dev/null \
  || wget --no-check-certificate -qO - "https://${PUBLIC_APT_URL}/apt-repo/pubkey.gpg" 2>/dev/null | apt-key add - 2>/dev/null \
  || echo "WARNING: failed to import apt key; install may fail." >&2

# --- install tsr ---
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y tsr

# --- pin this receiver to the location + force a clean re-registration ---
CONFIG="/usr/local/etc/tsr/config.toml"
[ -f "$CONFIG" ] || { echo "ERROR: $CONFIG missing after install"; exit 1; }
set_field() { sed -i "/^\[$1\]/,/^\[/ s/^$2 *=.*/$2 = $3/" "$CONFIG"; }
systemctl stop tsr 2>/dev/null || true
set_field registration location_id "$LOCATION_ID"
set_field tsr_config   installed   false
set_field tsr_config   cert        '""'
grep -nE '^\[(registration|tsr_config)\]|location_id|^installed|^cert' "$CONFIG"

# --- start: it registers against the new location on boot/restart ---
systemctl enable tsr 2>/dev/null || true
systemctl restart tsr
echo "tsr restarted; registering against location_id=$LOCATION_ID"
PROVISION
```

---

## Step 7 — Verify

```bash
systemctl status tsr --no-pager            # active (running)
journalctl -u tsr -b | grep -iE 'phone home|regist|web server|location'  # phoning home + registered
sudo ss -tlnp | grep ':80'                 # LAN control server bound
grep -E 'location_id|^installed|^cert' /usr/local/etc/tsr/config.toml   # installed=true, cert populated after first phone_home
```

The receiver should appear online for **location `<LOCATION_ID>`** in the
backend/PWA within a minute or two. It renames its hostname to
`<location>-<device>` once registered.

> **TLS (Phase 2):** once `RECEIVER_TLS_CERT_PULL_PLAN` lands, the cert arrives on
> phone_home automatically. Until then, if this receiver needs `:443`, `scp` the
> location's `fullchain.pem` + `privkey.pem` to `/usr/local/etc/tsr/certs/`
> (tsradmin-owned) — see `RECEIVER_TLS_RUNBOOK.md` Step 5.
