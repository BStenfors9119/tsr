# Prism ↔ Receiver streaming — next steps

Context: beam stream was choppy (1-2s burst / 1-2s pause) and receivers no longer
stayed in sync after moving prism to Windows IoT + Magewell Quad HDMI capture.
Root causes: cvlc on Pi Zero can't software-decode 1080p**30** (old setup ran 12fps),
the receiver killed/respawned cvlc on every drift (1.8s cache refill), and sync
messages were silently dropped (server sends them as WS **text**, receiver only
read binary). Hardware note: i9-14900K has ample CPU, so software libx264 is fine —
no need for Quick Sync / iGPU.

## Changes already made (committed to working tree, NOT yet deployed)

- **`prism/core/_scripts/ps/ffmpeg-muxer.ps1`** (+ mirror `prism/_package/exe/release/_scripts/ffmpeg-muxer.ps1`)
  - `-r 30 → -r 12` (the key fix), `-g 90 → 30`, `-bufsize 16M → 8M`, `-bf 0 → 1`,
    `crf 25 → 20`, restored `yadif` deinterlace + `setpts+0.25`, `max_delay 600000 → 300000`.
  - Ported from the proven Linux `ffmpeg-muxer.sh`, minus VAAPI (SW decode is fine on the i9).
- **`receiver/src/beam/mod.rs`**
  - Resync no longer kills/respawns cvlc (was forcing ~1.8s refill stalls).
  - Player stdin write no longer `.unwrap()` panics on broken pipe.
  - Added `is_text()` branch to actually parse the server's `sync` messages.
  - Applies group-alignment delay **once at startup** (not every tick — repeating
    would accumulate latency). Flag: `initial_sync_applied`.
  - Verified: `cargo zigbuild --release --target aarch64-unknown-linux-gnu.2.36` compiles.

- **`prism/core/_scripts/ps/ffmpeg-streamer-with-ad-space.ps1`** (+ mirror in `_package`)
  - **ROOT CAUSE of the "broken record" audio (and residual chop): `-re` on the
    live dshow input.** `-re` throttles input reads and is for file inputs only;
    on live capture it reads slower than the Magewell produces, so the 200M
    rtbuf fills and drops frame bursts every 1-2s (confirmed via
    `real-time buffer ... too full ... frame dropped!` warnings). Removed from
    the live-capture branch; the file/image loop branches keep it.
  - `-filter:a` now `aresample=async=1000,adelay=300:all=1` — continuous jitter
    compensation for the wallclock'd dshow audio. (Do NOT add `first_pts=0`:
    tried, it stalled audio and blocked the FLV interleave → video chop. And
    `async=1` only corrects the stream start — must be a real budget like 1000.)
  - `$LogLevel` quiet → warning in streamer + muxer: quiet hid the rtbuf
    warnings that identified this. Keep warning.

- **`prism/core/_scripts/ps/ffmpeg-muxer.ps1`** (+ mirror) — Pi decode-load cuts,
  aimed at the residual WS-path skipping (cvlc at 135-145% CPU, sticky
  arm-freq-cap bit `get_throttled=0x20000` on the test Zero 2 W):
  - audio `64k/22050/stereo` → `32k/16000/mono` (announcer-grade is fine; mono
    halves audio decode + HDMI resample + ALSA work)
  - video: **720p is the default** (Bryan A/B'd; at the rate cap 720p gets
    ~2.25x the bits/pixel and halves Pi decode). Motion-pixelation tuning:
    maxrate 4M→6M / bufsize 12M, preset veryfast→faster, lanczos downscale.
  - **VERIFIED CLEAN: combined dshow input + aresample fixed the audio
    hiccups on both HLS and the Pi/WS path.**
- **Ad-space filtergraph re-enabled** in the streamer (QR right panel +
  scrolling ticker, slide in/out on a 900s cycle): rebuilt from the
  commented-out original with fixes (dead animate-out branch, audio leg
  [2:a]→[0:a] + aresample/adelay moved into the graph, escaped drawtext
  paths, final format=yuv420p so x264 doesn't emit 4:4:4, zmq stage only when
  ZmqPort given). New `-AdPanels both|qr|ticker|none` param picks elements.
  Streamer encode also bumped: crf 25→22, ultrafast→faster, maxrate 8M
  (first encode was the quality ceiling for HLS and the muxer).
  Filtergraph validated end-to-end with synthetic inputs on Linux ffmpeg.
- **`prism/core/src/streamliner/mod.rs`** — muxer stdout read buffer 1KB → 16KB.
  Each read becomes one WS message; 1KB meant ~400 msgs/sec through every hop,
  ending in 400 wakeups + write/flush pairs per second on a Pi that's also
  software-decoding 1080p. Suspected contributor to the residual audio
  "record skipping" on the WS path (HLS, which has none of this per-message
  overhead, plays clean). Needs a prism rebuild for the Windows box.

- **`prism/core/_scripts/ps/ffmpeg-streamer-with-ad-space.ps1`** (+ mirror) —
  combined the separate `video=` and `audio=` dshow inputs into ONE
  `-i "video=...:audio=..."` input and added `-audio_buffer_size 80`
  (audio map `2:a:0?` → `0:a:0?`; QR image is now input 1). Rationale: audio
  hiccups were audible even in buffered HLS playback ⇒ baked into the encode ⇒
  upstream of both HLS and the WS muxer. Two separate dshow inputs = two
  capture graphs with two clocks = the classic cause of audio sample gaps.
  **Gate before deploying:** record 30s straight off the device
  (`ffmpeg -f dshow -sample_rate 48000 -i "audio=Audio (00-0 Pro Capture Quad
  HDMI)" -t 30 cap.wav`) and listen — if the WAV already hiccups, the problem
  is the Magewell driver/HDMI source (check source box outputs PCM, not
  Dolby bitstream) and no ffmpeg flag will fix it.

## Deploy (do after reboot)

1. **Windows prism box** (`10.24.3.7` / `10.24.3.24`):
   - Copy updated `ffmpeg-muxer.ps1` → `C:\Program Files\TSR Prism\_scripts\`
   - Restart the prism / beam service.
2. **Pi receivers:**
   - Clean rebuild so all arch/glibc variants are produced:
     `cd receiver/_package && bash _release.sh patch false all` (adjust args as usual)
   - Install the new `.deb` on **one test Pi** first, then a second to check sync.

## Verify

- Single receiver: stream should be smooth, no 1-2s burst/pause.
- Two+ receivers: should play roughly in lockstep. Watch receiver logs for
  `Applying one-time startup alignment delay of Nms`.
- If a player dies, log shows `Player stdin write failed ... ending beam thread`
  instead of a panic.

## If still choppy (tuning knobs)

- Drop muxer fps further: `-r 12 → -r 10`.
- Lower cvlc latency in `receiver/src/beam/mod.rs` cvlc args:
  `--network-caching=1800` → ~800-1000 (less buffer = lower latency, more jitter-sensitive).
- Confirm the Magewell HDMI source: if it's 1080i, keep `yadif`; if progressive, `yadif` is wasted work.

## Follow-up (optional, for tighter sync)

Server `delay` = `server_ts - min_ts` is coarse and clock-skew sensitive — good for
rough startup alignment only. For frame-accurate multi-receiver sync, improve the
server-side computation (`prism/core/src/beam/mod.rs`, the `client_timestamp` handler)
to send each client a true differential offset. Ask Claude to take this on once the
basics are confirmed smooth on real hardware.

## Also pending from earlier this session (unrelated)

- `receiver/_package/_release.sh`: added `mkdir -p ./tsr/usr/local/bin` so the deb
  actually includes the `rustic-tsr` binary (was silently missing). Already fixed.
- `prism/.gitmodules`: removed stale `tsr-beam-manager` submodule entry. Already fixed.
