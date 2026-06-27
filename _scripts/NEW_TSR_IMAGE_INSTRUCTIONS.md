# Imaging a new TSR receiver — `new-tsr-receiver.sh`

Flash one SD card and get a **fully installed TSR receiver, pinned to a specific
location**, with nothing to do on the Pi afterward. One command does the whole
thing: flash → bake the first-run provisioner → wire it to run once on first boot.

This replaces `rpi-imager` (which on Silverblue is only a sandboxed Flatpak that
can't cleanly write a raw SD card). The script does the `dd` flash itself and
bakes in the repo's existing first-run system (`receiver/_tooling/first-run/`).

---

## What happens, end to end

1. **You run the script** (on this workstation) with a location id, a password,
   and optionally Wi-Fi.
2. It **downloads** the official Raspberry Pi OS Lite (Bookworm) image (cached in
   `~/.cache/tsr-images`) and **`dd`s it** to the card.
3. It **bakes `firstrun.sh`** for that location (via `make-firstrun.sh`), drops it
   on the boot partition, and installs a **self-disabling one-shot systemd unit**
   (`tsr-firstrun.service`) on the root partition.
4. **On the Pi's first boot**, that unit runs once and:
   - creates the **`tsradmin`** user + enables **SSH** (password auth),
   - joins **Wi-Fi**,
   - waits for network, adds the apt repo, and **`apt-get install tsr`**
     (VPN mirror `10.24.3.46:1063` first, public `apt.sodapopsystems.com` fallback),
   - writes **`location_id`** into `/usr/local/etc/tsr/config.toml` and forces a
     clean (re)registration so the receiver installs against the **right venue**
     (not the shipped demo `location_id = 9`),
   - then **disables itself** so it never runs again.

---

## Prerequisites (one-time)

- You're on the TSR workstation (Fedora Silverblue). These tools must be present
  (they already are): `dd`, `xz`, `lsblk`, `curl`, `openssl`, `findmnt`, `awk`,
  and `udisksctl`/`umount`.
- An SD card in a **USB card reader**.
- Network access to download the OS image (first run only; it's cached after).

No `rpi-imager` needed.

---

## Usage

```
./_scripts/new-tsr-receiver.sh --location-id <id> --password <pw> [options]
```

### Required
| Flag | Meaning |
| --- | --- |
| `--location-id ID` | Numeric TSR location id this receiver registers to. |
| `--password PW` | `tsradmin` SSH password. Hashed before it touches the card; if omitted you're prompted (hidden). |

### Wi-Fi (optional — see "one image for the fleet" below for the alternative)
| Flag | Meaning |
| --- | --- |
| `--ssid SSID` | Wi-Fi network to join on first boot. |
| `--psk PASS` | Wi-Fi password (8–63 chars). |
| `--country CC` | Wi-Fi regulatory country. Default `US`. |

### Image / device
| Flag | Meaning |
| --- | --- |
| `--hostname NAME` | Initial hostname (valid DNS label). Default `new-tsr-receiver-<location-id>` (so a fresh receiver is obvious on the LAN). The receiver may later rename itself to `<location>-<device>` at runtime. |
| `--arch 64\|32` | `64` = arm64 (Zero 2 W / Pi 3+), `32` = armhf (Zero W / legacy). Default `64`. |
| `--device /dev/sdX` | Target card. Omit to auto-detect a removable USB disk. |
| `--image FILE` | Use a local `.img`/`.img.xz` instead of downloading. |
| `--yes` | Skip the typed device confirmation (unattended). |
| `--list` | List the removable USB disks you can write to (and the off-limits system disk), then exit. No other args needed. |

---

## Examples

**Typical: arm64 receiver for location 42, with venue Wi-Fi**
```bash
./_scripts/new-tsr-receiver.sh \
  --location-id 42 --password 'a-strong-password' \
  --ssid TSR-RECEIVERS --psk 'venuepass' --arch 64
```

**Legacy Zero W (32-bit), Wi-Fi supplied later on the card**
```bash
./_scripts/new-tsr-receiver.sh \
  --location-id 42 --password 'a-strong-password' --arch 32
```

**Pick the card explicitly and skip the confirmation (scripted)**
```bash
./_scripts/new-tsr-receiver.sh \
  --location-id 42 --password 'pw' --ssid TSR-RECEIVERS --psk 'venuepass' \
  --device /dev/sdc --yes
```

---

## Picking the card / safety

Not sure which device is the card? List them first:

```bash
./_scripts/new-tsr-receiver.sh --list
```

It prints the removable USB disks (empty multi-slot-reader slots filtered out)
plus the system disk it will refuse, e.g.:

```
Removable USB disks (valid --device targets):
  DEVICE        SIZE     TRAN  MODEL
  /dev/sdc      7.4G     usb   MassStorageClass

System disk (NEVER written, refused as a target): /dev/nvme0n1
```

You don't need `--device` unless you want to: the script scans for a **removable
USB disk** (`RM=1`, `TRAN=usb`, `TYPE=disk`, non-empty) and, if there's exactly
one, proposes it. Multiple matches → it lists them and asks you to pass `--device`.

Guard rails before it writes anything:
- refuses your **system disk** (whatever backs `/`),
- refuses any **non-removable** device,
- **auto-unmounts** the card's partitions (desktop auto-mounts them on insert),
- unless `--yes`, makes you **retype the device name** to confirm.

If you ever get "could not unmount all partitions," something is still using the
card — close any file manager window on it and retry.

---

## One image for the whole fleet (Wi-Fi/location via boot files)

Instead of baking Wi-Fi per card, you can flash with just `--location-id` +
`--password`, then drop per-venue files on the **boot partition** (FAT, auto-mounts
when you reinsert the card). `firstrun.sh` reads them at boot:

```bash
# location id (only needed if you didn't pass --location-id)
echo 42 > /run/media/$USER/bootfs/tsr-location-id

# Wi-Fi
cat > /run/media/$USER/bootfs/tsr-wifi.txt <<'EOF'
ssid=BarWiFi
psk=wifipass
country=US
EOF
```

If no Wi-Fi is supplied at all, first boot assumes **wired/preconfigured**
networking and continues.

---

## After flashing — verify the first boot

1. Eject the card, put it in the Pi, power on. First boot does the install +
   register; give it **~2–5 minutes** (it waits for network, then `apt`).
2. **Check progress without a screen:** the run logs to
   `/var/log/tsr-firstrun.log` *and mirrors it onto the boot partition* as
   `tsr-firstrun.log`. If the Pi never comes online, pull the card and read that
   file — you'll see the apt install, the `location_id` edit, and the re-register.
3. Once it's up:
   ```bash
   ssh tsradmin@<pi-ip>
   journalctl -u tsr-firstrun        # the one-shot's output
   systemctl status tsr              # the receiver service
   cat /usr/local/etc/tsr/config.toml | grep -A3 '\[registration\]'   # location_id
   ```
4. Confirm the receiver shows up under the right location in the backend / app.

> **First card is the proof run.** Once you've confirmed one card boots,
> installs, and registers to the correct location, the same flow is good for the
> whole fleet.

---

## apt mirrors

`firstrun.sh` writes both mirrors to `/etc/apt/sources.list.d/sp.list`, in order:

```
deb [...] http://10.24.3.46:1063/apt-repo stable main      # VPN/LAN — used on the VPN (e.g. HQ)
deb [...] https://apt.sodapopsystems.com/apt-repo stable main   # public fallback (venues)
```

On the VPN it installs from the LAN host (fast); off the VPN that line just warns
and apt falls back to the public mirror. Same signing key covers both. The VPN URL
is one line at the top of the apt block in
`receiver/_tooling/first-run/firstrun.sh` if it ever moves.

---

## Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| Pi never reachable, no `tsr-firstrun.log` on the boot partition | The one-shot didn't fire. Reflash; if it recurs, switch wiring to the `cmdline.txt systemd.run=` hook. |
| Log shows `apt-get install tsr` failed | Pi couldn't reach either mirror — check Wi-Fi joined and the network-wait (~5 min) didn't expire. |
| Registered to the wrong/`9` location | `location_id` didn't get set before the service started — check the log's "config.toml after edits" block. |
| `make-firstrun.sh not found` | Run the script from the meta-repo; it expects `receiver/_tooling/first-run/make-firstrun.sh` relative to `_scripts/`. |
| Wi-Fi never connects | Wrong PSK/SSID/country, or a Zero 2 W needing the 5 GHz dongle — for first-boot use a 2.4 GHz network the onboard radio can reach. |

---

## Related files

- `_scripts/new-tsr-receiver.sh` — this flasher.
- `receiver/_tooling/first-run/firstrun.sh` — the first-run provisioner template (baked per card).
- `receiver/_tooling/first-run/make-firstrun.sh` — substitutes location/password/Wi-Fi into the template.
- `receiver/_tooling/first-run/README.md` — the first-run system's own docs.
