# PRISM — Venue Spec Sheet

**Precision Routing and Integrated Stream Manager**
*One on-site unit. Up to 20 TVs. 4 games at once.*

---

## At a glance

| Spec | Per PRISM unit |
| --- | --- |
| **TSR Receivers (TVs) driven** | **Up to 20** |
| **Simultaneous beams (independent games)** | **4** |
| **Capture inputs** | 4× HDMI (Magewell Pro Capture Quad HDMI) |
| **Video per beam** | 720p, synchronized multi-screen, ~5 Mbps |
| **On-screen revenue layer** | QR side panel + scrolling ad ticker, 15-min rotation |
| **Included venue network** | Ubiquiti UDR7 router (2.5 GbE) + 2 Long-Range APs |
| **Receiver link** | 5 GHz Wi-Fi (Raspberry Pi Zero 2 W + dual-band dongle) |

> **One sentence:** A single PRISM unit takes in 4 live HDMI sources and beams up to 20 synchronized, ad-bearing screens across the venue over its own dedicated Wi-Fi network.

---

## What "4 beams" means

The Magewell Quad capture card gives PRISM **four independent HDMI inputs** — four different sources (cable boxes, streaming sticks, in-house feeds) encoded into four separate **beams** at the same time. Put four different games on the walls simultaneously, each its own synchronized stream, each with its own ad layer.

Four is the hardware ceiling of the capture card — **not** a limit of the PRISM machine, which runs all four encode pipelines with headroom to spare.

## What "20 TVs" means

Every TSR Receiver pulls a beam over the venue's 5 GHz Wi-Fi and drives one TV. Twenty receivers can split across the four beams however the venue wants — e.g. five TVs on each of four games, or eighteen on the marquee game and two on a side game.

Twenty is a **conservative, comfortable** number on the included network, with margin to grow.

---

## Why the network is part of the kit

A sports bar at capacity is a hostile radio environment. The TSR kit ships its **own** managed network so the screens never compete with the crowd:

- **Ubiquiti UDR7 router + 2 Long-Range access points**, pre-configured.
- The 20 TVs are split across **two 5 GHz radios on separate channels** — roughly 10 TVs per AP, leaving each radio at a fraction of its capacity even with the room full.
- **Patrons are steered onto a separate band/guest network**, so customer phones never starve the screens. This is the single biggest reason TSR beams stay rock-solid during a packed game.

This is why the spec is dependable rather than best-effort: the deployment that guarantees it is *in the box*.

---

## Scaling beyond 20

More TVs don't need a bigger PRISM unit — they need more coverage:

- **Add a Long-Range AP** → another ~10–15 screens on a fresh 5 GHz channel.
- **Wire it with MoCA** (beams over the venue's existing in-wall coax) → airtime stops mattering entirely; limited only by node count (~15 TVs per coax network).

The PRISM unit itself — i9-class encoder, 2.5 GbE networking — has ample headroom; growth is a network add, not a hardware swap.

---

## The bottom line

| You get | Per unit |
| --- | --- |
| Up to **20 TVs** driven | ✅ |
| **4 different games** at once | ✅ |
| **Synchronized** video across every screen on a beam | ✅ |
| **Revenue layer** (QR + ad ticker) on every beam | ✅ |
| **Dedicated venue Wi-Fi** included and tuned | ✅ |
| Room to **grow without new PRISM hardware** | ✅ |

*Figures assume the included Ubiquiti UDR7 (or better) + dual Long-Range AP kit and TSR Receivers on 5 GHz. Larger venues scale by adding access points or wiring with MoCA.*
