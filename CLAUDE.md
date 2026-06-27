# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A meta-repo for **TSR (The Sports Remote)** — a system for managing TVs and sports-game scheduling across receivers installed at venues (bars, restaurants). The top level has no build of its own; all real code lives in git submodules (see `.gitmodules`). Almost every task starts by `cd`-ing into one of them and reading that submodule's CLAUDE.md / README.

## System map — which submodule does what

The pieces talk to each other over HTTP. The **backend** (`api.thesportsremote.com`) is the hub; everything else is a client of it, except the receiver which is also poked directly over the local network.

| Path | Stack | Role |
| --- | --- | --- |
| `backend/` | Node.js + Express, MySQL, Firebase, GCP. Entry: `server.js`. Run: `npm run dev` (uses `NODE_ENV=devMac` + `auth.json`). | The authoritative REST API at `api.thesportsremote.com/api/*`. Auth, persistence, FCM push, Stripe, schedule data. No CLAUDE.md yet; legacy babel-node code (package name `CSV-Back-End`). |
| `cloud/` | GKE / GCP YAML, Cloud Functions, ingress, cert-manager. | Deployment & infra for the backend and supporting services. Not application code — config and ops scripts. Channel-change logs land in the `log-channel-change` Cloud Function here. |
| `mobile/` | React Native (Redux + Thunk, React Navigation v7). | Operator app used at venues: device pairing (WiFi + BLE), receiver group management, channel/game scheduling. **See `mobile/CLAUDE.md`.** |
| `receiver/` | Rust (actix-web 4) running on a Raspberry Pi at each TV. | On-device HTTP server `rustic-tsr`. Drives IR (pigpio), HDMI-CEC, and a WebSocket video "beam." Phones home to backend every minute. **See `receiver/CLAUDE.md`.** |
| `www/` | Vanilla JS + Web Components, Node server, Docker. | Public marketing/account site (`thesportsremote.com`). **See `www/CLAUDE.md` and `www/SPECS.md`.** |
| `pwa/` | Vite + vanilla JS + Lit + Web Awesome (no TypeScript, no framework). Currently a scaffold. | Newer PWA for receiver management — installable, offline-capable via `vite-plugin-pwa` (Workbox). **See `pwa/CLAUDE.md` and `pwa/SPECS.md`.** |

Two stale-looking siblings to ignore unless asked: `.www-backup/` (snapshot of an old `www`) and `www/` itself was excluded from the meta-repo via `.gitignore` at one point — check `git status` before assuming a www change should be committed at the root.

## Cross-cutting facts

- **Single API base:** `https://api.thesportsremote.com/api/`. Mobile, pwa, www, and the receiver all hit it. When changing an endpoint, check every client submodule for callers.
- **Receiver ↔ cloud contract:**
  - Install: `POST /api/locations/{location_id}/pis`
  - Phone home (1/min from each Pi): `POST /api/locations/pi/phoneHome` → returns `{locPi, schedule}`
  - Power settings: `POST /api/locations/pi/updatePowerSetting`
  - The receiver also accepts direct LAN HTTP from clients on port 80 — `/api/channel`, `/api/power`, `/api/source`, `/api/command`, `/api/open/beam/{player}`.
- **Push:** FCM topics from the backend drive real-time updates in the mobile app.
- **Auth:** JWT-based; the receiver stores its JWT in `config.toml` after first registration. Mobile / pwa attach auth headers via Axios.
- **Specs & planning docs live in `_specs/`** — the meta-repo root `_specs/` holds cross-cutting / multi-submodule plans (TLS, self-recovery, cert-pull, imaging runbooks), and each submodule has its own `_specs/` for submodule-specific specs (e.g. `receiver/_specs/`). Put new `*_PLAN.md` / `*_SPEC.md` / runbooks there — don't scatter them at repo roots. (`CLAUDE.md` stays at root.)

## Working in submodules

- Submodules track their own remotes (each is a separate GitHub repo under `BStenfors9119`). Commit, branch, and push from inside the submodule directory, not the meta-repo root.
- After pulling at the root, run `git submodule update --init --recursive` to sync submodule pointers.
- `.gitmodules` is the source of truth for which subdir maps to which remote.

## Known gotchas (from prior sessions)

- **Mobile dev tree is elsewhere:** for actual React Native work, use `/var/home/bstenfors/dev/tsr-mobile`, not the `mobile/` submodule inside this repo. The submodule here is the meta-repo pointer; iteration happens in the standalone clone.
- **Mobile npm install:** in `tsr-mobile`, `npm install` requires `--legacy-peer-deps` (a forked `material-ui` pins an old `react-native-vector-icons`).
- **Receiver `cargo test`** hits the live backend — treat the tests as integration tests against production, not unit tests.
- **Receiver `ENV=dev`** flips path resolution between `./` (cwd) and `/home/{pi,tsradmin}/tsr/...`; always run from the project root when developing locally.