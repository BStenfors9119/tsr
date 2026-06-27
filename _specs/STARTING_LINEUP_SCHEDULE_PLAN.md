# Starting Lineup as a Schedule/Preset Target — Plan

## Goal
Let a repeatable schedule or preset entry target **"Starting Lineup"** instead of a
fixed channel. When the entry fires, the system tunes the receiver to the *current
game from the venue's curated Starting Lineup* on the *best channel* for that game.

"Best channel" = **a channel of that game that is a location favorite, else the
first channel the location subscribes to, else the first listed channel.**

**When there is NO live lineup game at the fire time, fall back to a RANDOM channel
from the location's Shuffler set** (`getLocationShufflerChannels`). If the Shuffler
set is also empty, leave the TV alone.

## Decision tree (at fire time, backend)
1. Current live lineup game for the location?
   - **Yes** → from that game's channels: favorite-in-event → else first subscribed →
     else first listed.
   - **No** → random channel from the location's Shuffler channels → else null (skip).

## How schedules execute (established)
Receivers self-execute. Each Pi pulls `{schedule, repeatSchedule}` on its 1-minute
phoneHome (`backend/app/locations/locations.api.js` → `loadPiSchedule` /
`handlePhoneHomeResponse`) and, in `receiver/src/tsr/mod.rs` `process_schedule`,
tunes to the entry's `channel` when now is within a 5-minute grace of `start_time`.

**Consequence:** a dynamic channel must be resolved **server-side, in the phoneHome
response**, so the receiver always receives a concrete channel and stays unchanged.

## Data already available server-side
- `getLocationStartingLineup(locationId, today)` — curated picks, ordered by
  `game_start ASC`, prior-day pruned. Snapshot carries `key` (`matchup@gameDate`),
  `gameId`, `matchup`, `gameDate`, `league` — **but NOT channels.**
- `getConsolidatedForecast(forecastInfo, sqlConn, config)` (exported, `games.api.js`)
  — full games for a `lineupId`+`cityId`, each game's `providers[0].channels` =
  `[{ channel, network, stationLogo, callsign, package }]`. DB-only, no external API.
- `getLocationChannelFavorites(locationId)` — `[{ id, location_id, channel }]`
  (location-scoped favorite channel numbers).
- `getLocationProviderPackages(locationId)` — `[{ id, name, active }]` the venue's
  subscribed packages (used for the subscribed-channel fallback).
- `getLocationShufflerChannels(locationId)` (backend `shuffler.api.loadShuffleChannels`)
  — the venue's Shuffler channel set; source for the no-live-game random fallback.
- `getLocationByPiId(piId)` — returns `l.*` incl. the location's `lineup_id` + `city_id`,
  needed to fetch the game's channels.
- `getGamesForecast(gameDateYYYYMMDD, lineupId, cityId)` — `games_scheduled_matched`
  rows (one per game/channel) carrying `channel` + `package`; the LIGHT path to a
  game's channels (no GCS / no scores / no processListings, unlike
  `getConsolidatedForecast`). Match rows to the lineup entry by `gameId` (fallback
  matchup). **Verify on a dev deploy:** the exact `gameDate` format and the
  `gameId`/`matchup`/`channel`/`package` column names on `games_scheduled_matched`.

## Design

### 1. Sentinel storage (no schema change)
A schedule/preset entry stores `channel = 'STARTING_LINEUP'` in
`location_pi_schedules`. It round-trips through the existing
`/scheduler/:locationId/schedule/batch` save path untouched (channel is an opaque
string today).

### 2. PWA
- `pwa/src/location/location-auto.pres.js` group editor: add a **"Starting Lineup"**
  option to the channel `<select>` (above the networks, alongside "TV ON"/"TV OFF").
  Value = `STARTING_LINEUP`.
- Schedule list display: render the label "Starting Lineup" when an entry's stored
  channel is the sentinel (`location-auto.pres.js` + `schedules.service.js` labels).
- Define the sentinel once in a shared constant.

### 3. Backend resolver — `app/locations/lineupResolver.js`
`resolveLineupChannel({ locationId, lineupId, cityId, tzOffset, now })` → `string | null`
1. `getLocationStartingLineup(locationId, today)` → entries (ordered).
2. **Pick the current game:** first entry that is *live now* — `game_start <= now + LEAD`
   and `game_start >= now - LIVE_WINDOW` (defaults: `LEAD = 15m`, `LIVE_WINDOW = 4h`,
   matching the lineup's own expiry grace). Lineup order (earliest `game_start`) breaks
   ties → "top-most live game." No live entry → return `null`.
3. **Get that game's channels:** `getConsolidatedForecast` for the location, match the
   game by `gameId` (fallback `matchup@gameDate` key) → `channels[]`.
4. **Pick the channel:**
   - `favSet = getLocationChannelFavorites(locationId)`. If any `channels[].channel`
     is in `favSet` → that channel (first in listed order).
   - else first channel whose `package` is `basic`/empty OR ∈ the location's subscribed
     package names (`getLocationProviderPackages`) → "first subscribed."
   - else first listed channel.
5. Return the channel string, or `null` if no game / no channels.

### 4. Hook into phoneHome (`loadPiSchedule` / `handlePhoneHomeResponse`)
For each schedule + repeatSchedule entry with `channel === 'STARTING_LINEUP'`:
- Only resolve when the entry is **near its fire window** (`start_time` within the
  receiver's grace ± a small margin) — so the vast majority of phoneHomes do nothing.
- Replace the sentinel with the resolved channel. If the resolver returns `null`
  (no live game), **drop/deactivate that entry in the response** so the receiver
  doesn't try to tune to a sentinel string.
- **Memoize** the per-location forecast + resolution for ~30–60s so co-located Pis
  phoning home in the same window don't each rebuild the forecast.

### Performance notes
- `getConsolidatedForecast` is a DB query (no TV-listings API call), but non-trivial
  (~all games for the lineup + score join + processListings). Gating by fire-window
  proximity + the short per-location memo keeps it off the common phoneHome path.
- Everything else (lineup, favorites, packages) is a cheap single proc call.

## Open / default decisions (override if wrong)
- **Live-game window:** `LEAD = 15m` future, `LIVE_WINDOW = 4h` past. (Tunable.)
- **No live game at fire time:** skip the channel change (leave the TV as-is).
- **Subscription source of truth:** the forecast channel's single `package` field +
  `getLocationProviderPackages`. (The PWA's many:many map is richer but client-side;
  the single field matches what the listings actually show.)

## Out of scope (v1)
- Re-resolving mid-game if the "best" channel changes after the tune fires (we resolve
  once, at the fire window).
- Per-receiver (vs per-location) channel preferences.
