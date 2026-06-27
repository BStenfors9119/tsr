# Receiver self-recovery — implementation spec (next build)

_Spec written 2026-06-15. One change set covering the two recovery gaps that
make a stuck receiver a manual truck-roll / SSH-rescue today. Supersedes
`RECEIVER_WATCHDOG_PLAN.md` (folded in here as Part A)._

## The problem: three stuck states, one already covered

| Stuck state | Covered today? | This doc |
| --- | --- | --- |
| **Alive but NIC wedged** — OS healthy, but WiFi NIC unresponsive so clients can't reach `:80` to change channels | ❌ **the biggest time-suck** | **Part B** — NIC-recovery watchdog |
| **Fully hung** — kernel/swap death, PID 1 can't run (Zero W class) | ❌ nothing | **Part A** — SoC hardware watchdog |
| Periodic catch-all | ✅ `reboot-receiver.timer` (Sun 03:00) | unchanged |

The three are complementary — keep all three. A is for when systemd is **dead**;
B is for when systemd is **alive** but the NIC isn't; the weekly timer is the
backstop. Together they cover every way a receiver goes dark short of hardware
failure.

> **Bootstrap caveat (applies to BOTH A and B):** each mechanism is installed by
> the package, and an already-offline Pi can't pull the package. So neither can
> self-deploy to a currently-dark unit — those still need **one manual power
> cycle** to come back, update, and *then* be protected. This stops the *next*
> incident, not the current one.

---

# Part A — SoC hardware watchdog (fully-hung Pi)

The BCM SoC has a hardware watchdog that fires **independent of systemd**. Wire
systemd to feed it, and a fully-hung Pi resets itself within ~15 s. This is the
**only** thing that recovers the swap-death class (`receiver-zerow-swap-thrash-hang`),
because a hung system can't run its own reboot timer.

**Mechanism:** `dtparam=watchdog=on` loads `bcm2835_wdt` (→ `/dev/watchdog`);
`RuntimeWatchdogSec=` makes systemd open and ping it; if PID 1's event loop
stalls past the timeout, the SoC resets. Does **not** catch an app-level hang
where PID 1 is healthy — that's Part B (NIC) or phase-2 (app `sd_notify`).

> **BCM hardware ceiling ~15 s.** `RuntimeWatchdogSec` **must be ≤ 15 s** or the
> kernel clamps it. Use **14 s**. This is the #1 watchdog-on-Pi gotcha.

### A.1 — new helper `_tooling/enable-hardware-watchdog.sh`

```bash
#!/bin/bash
# enable-hardware-watchdog.sh — arm the BCM SoC hardware watchdog so a FULLY
# HUNG Pi (kernel lockup / Zero W swap-death) resets itself. Complements the
# weekly reboot-receiver.timer, which only fires when systemd is still alive.
#
#   1. dtparam=watchdog=on in config.txt → bcm2835_wdt + /dev/watchdog (persist).
#   2. /etc/systemd/system.conf.d/10-tsr-watchdog.conf → systemd feeds the dog
#      (RuntimeWatchdogSec=14, under the ~15s BCM hardware ceiling) and keeps it
#      armed through reboot (RebootWatchdogSec=2min).
#   3. modprobe now + daemon-reexec so protection starts THIS boot when possible
#      (daemon-reload is NOT enough — manager config is only re-read on reexec).
#
# Idempotent and OS-aware (Bookworm puts config.txt under /boot/firmware).
# Run with sudo. Tolerant: postinst invokes it with `|| warn`.
set -e

KEY="dtparam=watchdog=on"
DROPIN_DIR="/etc/systemd/system.conf.d"
DROPIN="$DROPIN_DIR/10-tsr-watchdog.conf"

# --- 1. boot config.txt (persist across reboots) --------------------------
if [ -f /boot/firmware/config.txt ]; then
    CONFIG="/boot/firmware/config.txt"
elif [ -f /boot/config.txt ]; then
    CONFIG="/boot/config.txt"
else
    echo "ERROR: no config.txt at /boot/firmware/config.txt or /boot/config.txt" >&2
    exit 1
fi
echo "Using boot config: $CONFIG"

if grep -qE "^[[:space:]]*${KEY}[[:space:]]*$" "$CONFIG"; then
    echo "$KEY already present in $CONFIG — no change."
else
    printf '\n# TSR: enable SoC hardware watchdog (recovers a fully-hung Pi)\n%s\n' "$KEY" >> "$CONFIG"
    echo "Added ${KEY} to $CONFIG"
fi

# --- 2. systemd drop-in: feed the dog -------------------------------------
# RuntimeWatchdogSec MUST stay <= 15s (BCM hardware max) or the kernel clamps it.
mkdir -p "$DROPIN_DIR"
cat > "$DROPIN" <<'EOF'
# Managed by TSR enable-hardware-watchdog.sh. Recovers a fully-hung Pi that the
# weekly reboot-receiver.timer can't (a hung system can't run its own timer).
# RuntimeWatchdogSec must be <= 15s — the BCM2835/2711 watchdog hardware ceiling.
[Manager]
RuntimeWatchdogSec=14s
RebootWatchdogSec=2min
EOF
echo "Wrote $DROPIN"

# --- 3. conflicting daemon guard ------------------------------------------
# The standalone `watchdog` daemon also grabs /dev/watchdog and would fight
# systemd for it. We use systemd's RuntimeWatchdog, so make sure it's off.
if systemctl list-unit-files watchdog.service >/dev/null 2>&1; then
    systemctl disable --now watchdog.service 2>/dev/null \
        || echo "Warning: could not disable standalone watchdog.service; continuing." >&2
fi

# --- 4. try to activate THIS boot -----------------------------------------
modprobe bcm2835_wdt 2>/dev/null || true
if [ -e /dev/watchdog ]; then
    systemctl daemon-reexec 2>/dev/null \
        || echo "Warning: daemon-reexec failed; watchdog arms on next reboot." >&2
    echo "Hardware watchdog armed (RuntimeWatchdogSec=14s)."
else
    echo "NOTE: /dev/watchdog not present yet; dtparam takes effect on next reboot, then the dog arms."
fi
exit 0
```

---

# Part B — NIC-recovery watchdog (alive but NIC wedged)

The core product is **clients changing channels** — mobile/PWA POST to the
receiver's `:80` over the LAN, plus FCM cloud commands. When the WiFi NIC wedges
but the OS is fine, none of the other mechanisms help: the SoC watchdog won't
fire (PID 1 is healthy) and the weekly reboot is a week away. The old
`wifi-watchdog` *tried* this and was removed for false-resetting — so the design
below is built around **not repeating its mistakes**:

| Old `wifi-watchdog` mistake | Fix here |
| --- | --- |
| Pinged `8.8.8.8` (a WAN test) → a venue WAN blip nuked the NIC | Ping the **default gateway** — isolates "my link is dead" (act) from "WAN is down" (a reset won't help, so don't) |
| Acted on a **single** miss | **Debounce** — N consecutive failures (~4 min) before acting |
| Jumped straight to `rmmod brcmfmac` | **Escalate**: cheap soft recovery → reboot only as the certain last resort |
| No limit → could thrash | **Per-hour reboot cap** — then stop and log; a NIC that won't come back is hardware, not a reboot-loop |

No beam to protect (this is the channel-change path), so a reboot is a cheap,
certain terminator — a receiver whose gateway has been unreachable for minutes is
already not taking commands, so the ~45 s reboot costs nothing real.

> **Prevention first:** WiFi power-save is the #1 cause of Pi NIC lockups and is
> already disabled by `turn-off-wifi-powersave.sh` (postinst). On any unit that
> still wedges, confirm `iw dev wlan0 get power_save` says `off` and capture
> `dmesg | grep -iE 'brcmfmac|sdio|firmware'` — a `brcmf_fw_crashed` signature
> means the soft steps (L1) are useless on that hardware and it'll fall through
> to the radio bounce / reboot, which is fine.

### B.1 — new helper `_tooling/nic-recovery-watchdog.sh`

```bash
#!/bin/bash
# nic-recovery-watchdog.sh — keep the receiver reachable for channel-change
# commands by recovering an unresponsive WiFi NIC. Fills the "NIC wedged but OS
# alive" gap (SoC watchdog won't fire — PID 1 is healthy; weekly reboot too slow).
# Sanctioned replacement for the removed, too-aggressive wifi-watchdog.
#
# Health = DEFAULT GATEWAY reachability (not 8.8.8.8): a reset only fixes the
# local link, so a WAN outage must NOT trigger one. Debounced, escalating, and
# reboot-rate-limited. Runs as root via nic-recovery-watchdog.service.
set -u

IFACE="wlan0"
LOGFILE="/var/log/nic-recovery.log"
CHECK_INTERVAL=60          # seconds between checks
FAIL_THRESHOLD=4           # consecutive gateway-unreachable checks before acting (~4 min)
POST_ACTION_WAIT=15        # let a recovery step settle before re-testing
REBOOT_CAP=3               # max reboots per window before giving up (hardware fault)
REBOOT_WINDOW=3600         # 1 hour
# PERSISTENT (not /run) so the cap survives reboots and can detect a reboot-loop.
REBOOT_STAMP="/var/log/nic-recovery-reboots"

log() { echo "$(date -Is) $*" >> "$LOGFILE"; }
gateway() { ip route 2>/dev/null | awk '/^default/{print $3; exit}'; }
link_ok() { local gw; gw="$(gateway)"; [ -n "$gw" ] && ping -c2 -W2 "$gw" >/dev/null 2>&1; }

reboots_recent() {
    [ -f "$REBOOT_STAMP" ] || { echo 0; return; }
    local now; now="$(date +%s)"
    awk -v now="$now" -v win="$REBOOT_WINDOW" '$1 > now-win' "$REBOOT_STAMP" | wc -l
}

log "nic-recovery-watchdog started (iface=$IFACE threshold=$FAIL_THRESHOLD interval=${CHECK_INTERVAL}s)"
fails=0
while true; do
    if link_ok; then
        [ "$fails" -ne 0 ] && log "gateway reachable again after $fails consecutive failure(s)"
        fails=0; sleep "$CHECK_INTERVAL"; continue
    fi

    fails=$((fails+1))
    log "gateway unreachable ($fails/$FAIL_THRESHOLD)"
    [ "$fails" -lt "$FAIL_THRESHOLD" ] && { sleep "$CHECK_INTERVAL"; continue; }

    log "sustained local-link failure — starting recovery"

    # L1: re-associate (cheapest)
    nmcli device reconnect "$IFACE" >>"$LOGFILE" 2>&1 || true
    sleep "$POST_ACTION_WAIT"
    if link_ok; then log "recovered: nmcli reconnect"; fails=0; sleep "$CHECK_INTERVAL"; continue; fi

    # L2: bounce the radio
    nmcli radio wifi off >>"$LOGFILE" 2>&1 || true; sleep 2
    nmcli radio wifi on  >>"$LOGFILE" 2>&1 || true; sleep "$POST_ACTION_WAIT"
    if link_ok; then log "recovered: radio off/on"; fails=0; sleep "$CHECK_INTERVAL"; continue; fi

    # L3: reboot — certain, but rate-limited so a dead NIC can't reboot-loop
    recent="$(reboots_recent)"
    if [ "$recent" -ge "$REBOOT_CAP" ]; then
        log "ALERT: link still down after $recent reboot(s) in ${REBOOT_WINDOW}s — likely HARDWARE; NOT rebooting, will keep retrying soft recovery"
        fails=0; sleep "$CHECK_INTERVAL"; continue
    fi
    date +%s >> "$REBOOT_STAMP"
    log "soft recovery failed — rebooting ($((recent+1))/$REBOOT_CAP this window)"
    sync
    systemctl reboot || reboot
    sleep "$CHECK_INTERVAL"
done
```

> **Note — runs as `root`, separate from the root-dropped app.** This is its own
> service; it needs root for `nmcli radio`, `ip link`, and `reboot`. The
> `rustic-tsr` root-drop (LOCKDOWN F-R-07) is unaffected — that governs the app
> binary, not auxiliary system services.

> **Multi-radio note:** units with a 5 GHz dongle have both the dongle and onboard
> `wlan0` (see `receiver-wifi-dongle-fallback`). This watchdog targets `wlan0`
> (the always-present onboard radio, and the channel-change path's fallback). If
> a dongle-served unit needs dongle-specific recovery later, parameterize `IFACE`
> off `Device::dongle_interface()` — out of scope for v1.

### B.2 — new unit `_systemd/nic-recovery-watchdog.service`

```ini
[Unit]
Description=TSR NIC recovery watchdog (keeps the receiver reachable for channel changes)
After=network.target NetworkManager.service
Wants=network.target

[Service]
Type=simple
ExecStart=/usr/local/etc/tsr/_tooling/nic-recovery-watchdog.sh
Restart=always
RestartSec=10
User=root
Group=root
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
```

---

# Packaging — the one change set

### 1. `_package/copy-supporting-files.sh`

`TSR_TOOLING` (ends line 28) — add both scripts:
```bash
"disable-bluetooth.sh"
"enable-hardware-watchdog.sh"
"nic-recovery-watchdog.sh"
"nmcli-shim.sh")
```

`TSR_SYSTEMD_FILES` (line 79) — add the new unit:
```bash
"reset-tsr.timer"
"nic-recovery-watchdog.service"
"tsr.service"
)
```

### 2. `_package/tsr/DEBIAN/postinst`

**(a)** After the `disable-bluetooth.sh` block (~line 341), before the final
`chown -R … /usr/local/etc/tsr` — arm the hardware watchdog (Part A):
```bash
## Part A: arm the SoC hardware watchdog so a FULLY HUNG Pi (kernel/swap death)
## resets itself — the weekly reboot timer can't (hung system can't run its own
## timer). Tolerant; full effect after the next reboot if /dev/watchdog isn't up.
WATCHDOG_SCRIPT="/usr/local/etc/tsr/_tooling/enable-hardware-watchdog.sh"
if [ -f "$WATCHDOG_SCRIPT" ]; then
    chmod +x "$WATCHDOG_SCRIPT"
    bash "$WATCHDOG_SCRIPT" || echo "Warning: hardware-watchdog enable failed; continuing." >&2
else
    echo "Warning: $WATCHDOG_SCRIPT not found; skipping hardware-watchdog enable." >&2
fi
```

**(b)** In the SYSTEMD block — chmod the new unit alongside the others (~line 267):
```bash
chmod u+rxw /etc/systemd/system/nic-recovery-watchdog.service
```
chmod the watchdog loop script (near the other `_tooling` chmods is fine):
```bash
chmod +x /usr/local/etc/tsr/_tooling/nic-recovery-watchdog.sh
```

**(c)** After the existing `systemctl enable --now reset-tsr.timer` (~line 281),
enable the NIC watchdog (Part B):
```bash
## Part B: NIC-recovery watchdog — keeps the receiver reachable for channel
## changes when the WiFi NIC wedges but the OS is alive. Sanctioned replacement
## for the removed wifi-watchdog (this one is gateway-checked + debounced +
## reboot-capped, so it won't false-reset).
systemctl enable nic-recovery-watchdog.service
systemctl start nic-recovery-watchdog.service
```

No change to `reboot-receiver.timer`/`.service`. The existing wifi-watchdog
teardown block (postinst ~line 226) stays — it removes the *old* aggressive one;
this new service has a different unit name and does not collide.

---

# Verification (test Pi, after install + one reboot)

**Part A — hardware watchdog:**
```bash
ls -l /dev/watchdog                         # exists
systemctl show -p RuntimeWatchdogUSec       # = 14000000 (not 0)
journalctl -b | grep -i watchdog            # "Watchdog running with a timeout of 14s"
# Deliberate hang test — Pi should self-reset in ~15s:
echo c | sudo tee /proc/sysrq-trigger
```

**Part B — NIC watchdog:**
```bash
systemctl status nic-recovery-watchdog.service     # active (running)
tail -f /var/log/nic-recovery.log                  # heartbeat
# Simulate a wedged link (block the gateway) and watch it escalate without
# false-resetting on a brief blip:
sudo nmcli device disconnect wlan0    # then watch the log debounce → recover
```

---

# Phase-2 (optional, later) — app-level liveness

Catches *"`rustic-tsr` wedged but PID 1 + NIC both fine"* (neither A nor B sees it):
1. `tsr.service`: add `WatchdogSec=30s` (`Restart=always` already set).
2. In `rustic-tsr`, `sd_notify(WATCHDOG=1)` on a ~10 s timer, gated on a recent
   successful cron/phone_home tick (the `sd-notify` crate). systemd then restarts
   a hung *app* without rebooting the Pi. Deferred — needs app code + a liveness
   signal design; A and B need no Rust change.

---

# Build / deploy

Both parts are **package files only — no Rust change** — so a normal `.deb`
rebuild → `repackage-without-zstd.sh` → `deploy.sh`. Per standing guidance I'm
not building on this host (cross-compile only); **Bryan to build/package and
verify on a test Pi** with the checks above before fleet rollout. Remember the
bootstrap caveat: currently-dark units need one manual power cycle to receive
this build before either mechanism protects them.
