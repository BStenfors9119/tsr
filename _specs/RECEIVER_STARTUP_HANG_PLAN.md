# Receiver startup-hang fix — pick-up note

_Last updated: 2026-06-09. Context: on-site at Players Sports Grill / Kearny Mesa
(location_id 19). Device `kearny-mesa-24`, a **Pi Zero W** (armv6, Raspbian
bullseye), the 4th TV that wasn't taking mobile-app requests._

## TL;DR of where we are

- **Memory thrash on this Zero W: FIXED.** Was hanging from swap death, not
  SD/power. Removed the legacy node `tsr-updater` service + set `gpu_mem=64`.
  `free -h` now ~339 MiB available, swap 0. Don't revisit.
- **Startup hang (the real open item): root cause CONFIRMED, patch NOT written
  yet** (user asked to hold). This note is so we can resume cold.

## The startup hang — what it actually is

The receiver process runs (cron/phoneHome tick, splash, IR all work) but **never
binds port 80**, so the mobile app gets nothing and nothing logs on inbound
requests. `main()` does these in order:

```
src/main.rs:518  block_on(device_installed_check());      // sets default input via CEC
src/main.rs:519  block_on(update_power_settings());        // blocking POST, no timeout
src/main.rs:548  create_web_server().await?;               // <-- binds :80
```

Anything that hangs in 518/519 wedges the bind forever. Confirmed trigger here:
the **startup CEC input-set**. Path:

```
device_installed_check → set default input → TSR::change_channel("HDMI1")
  → logs "Loaded settings successfully" (src/tsr/mod.rs:171)
  → change_input() (src/tsr/mod.rs:405)
  → cec::run_action(SwitchToInput) spawns cec-ctl/cec-client  ← BLOCKS, no timeout
```

CEC shell-outs in `src/cec/mod.rs` use bare `.status()/.output()/.wait()` (no
`wait_timeout`). On a quirky/slow TV CEC bus the tool blocks indefinitely.
**HDMI unplugged hides it** (no bus → returns fast) — that's why it worked on the
bench (laptop = power only, same WiFi/backend) but hung on the cable box. The
differentiator was HDMI, not power or network.

Diagnostic fingerprint: `ss -tlnp | grep :80` empty; journal last line
`Loaded settings successfully` with no `Starting TSR web server`;
`ps aux | grep cec` shows a stuck child.

## On-site workaround (keeps the TV working WITHOUT the patch)

The wedge only happens during startup, so sequence around it:
1. Boot with **HDMI unplugged**.
2. Wait for `:80`: `sudo ss -tlnp | grep ':80'` (or app reaches it).
3. **Then plug HDMI into the TV.** An already-bound server won't re-wedge; cron
   CEC runs in a separate task.

Or, if already hung with HDMI in: `sudo pkill -9 cec-ctl cec-client` → reaps the
stuck child → startup proceeds → `:80` binds.

Fragile against venue power blips (each reboot re-traps it) — that's why we want
the code fix.

## The patch to write (receiver submodule, on a branch)

1. **Timeout every CEC shell-out.** In `src/cec/mod.rs`, replace bare
   `.status()/.output()/.wait()` (around lines 536, 553, 579, 759-790, 820-825)
   with spawn + `wait_timeout` (~5s) that kills the child on expiry and treats
   timeout as `Outcome::Fallback`/error. Also fix `change_input`'s
   `.spawn().wait().expect(...)` in `src/tsr/mod.rs` (~line 405+) the same way.
   - `wait_timeout` crate is the easy path; check Cargo.toml / add dep.
2. **Bind the server before/independent of the blocking startup work.** Move
   `create_web_server()` ahead of (or run concurrently with) the `block_on`
   default-input set and cloud calls in `src/main.rs:518-519`, e.g. `tokio::spawn`
   the install/default-input + `update_power_settings` so the LAN server always
   comes up even if CEC or the WAN is uncooperative.
3. **Add `.timeout()` to the reqwest clients** (`reqwest::blocking::Client`):
   `src/tsr/mod.rs` `update_power_settings` (~1166), `phone_home` (~728, ~788),
   and any in `device_installed_check`. Same hang class on flaky venue WAN.

Principle: the LAN control server must never depend on CEC or the WAN at startup.

## Build + deploy reminders (this is an armv6 Zero W!)

- Build: `bash _scripts/build-armv6l.sh <version>` (rpi_tools toolchain at
  `$HOME/dev/rpi_tools/...`, `-Z build-std`, `--features vendored`). Needs
  `protoc` on the build host; armhf needs the libatomic shim (see receiver
  CLAUDE.md "Build & package").
- Package/deploy: `_scripts/build-deb.sh` → `repackage-without-zstd.sh` →
  `_scripts/deploy.sh <ip>` (lftp to the on-Pi apt repo).
- After install, verify: `sudo ss -tlnp | grep ':80'` binds **with HDMI plugged
  in**, and journal shows `Starting TSR web server`.

## Unrelated loose ends noticed this session (separate, lower priority)

- `Failed to create backup of config file: Permission denied (os error 13)` on
  every phoneHome — tsradmin can't write the root-owned config-backup dir after
  the root-drop. Backups silently not happening. Non-fatal.
- Backend `locations.api.js:688` logs `Error logging maintenance event … :
  undefined` — `executeQuery` rejects with `{error: err}` so it should read
  `err.error.message`; underlying cause likely missing `logLocationPiMaintenance`
  stored proc in prod DB.
- `config-mapping.sh` (node→toml migration) auto-detects `/home/tsradmin` which
  postinst creates first, so it misses legacy `/home/pi/...config.json` on old
  devices.
