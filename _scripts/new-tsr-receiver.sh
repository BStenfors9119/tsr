#!/usr/bin/env bash
#
# new-tsr-receiver.sh — flash a headless SD card that boots into a FULLY
# INSTALLED TSR receiver pinned to a specified location.
#
# On Silverblue we don't have rpi-imager, so this script plays its role: it
# flashes the official Raspberry Pi OS Lite (Bookworm) image with dd, then bakes
# the repo's first-run provisioner (receiver/_tooling/first-run/firstrun.sh, via
# make-firstrun.sh) onto the card and wires it to run ONCE on first boot. That
# first boot then: creates tsradmin+SSH, joins Wi-Fi, installs the `tsr` package
# from the SodaPop apt repo, writes location_id into config.toml, and registers
# the receiver against the right venue.
#
# Wiring: a self-disabling systemd one-shot unit (tsr-firstrun.service) runs the
# script and `systemctl disable`s itself on success — self-contained, no
# cmdline.txt edits, no reboot-loop risk.
#
# SAFETY: writes a whole-disk image. Refuses non-removable devices and the
# system disk, and (unless --yes) makes you retype the device name to confirm.
#
# Usage:
#   ./new-tsr-receiver.sh --location-id <id> --password <pw> [options]
#
# Required:
#   --location-id ID       numeric TSR location id this receiver registers to
#   --password PW          tsradmin SSH password (hashed before it touches the card)
#
# Wi-Fi (optional — else drop tsr-wifi.txt on the boot partition, or use wired):
#   --ssid SSID            Wi-Fi network to join on first boot
#   --psk  PASS            Wi-Fi password
#   --country CC           Wi-Fi regulatory country. Default US.
#
# Image / device:
#   --hostname NAME        initial hostname. Default new-tsr-receiver-<location-id>
#                          (so it's obvious on the LAN). The receiver may later
#                          rename itself to <location>-<device>.
#   --arch 64|32           arm64 (Zero 2 W / Pi 3+) or armhf (Zero W / legacy). Default 64.
#   --release CODENAME     OS to flash by Debian codename: bookworm (default),
#                          trixie, bullseye, … Picks the newest Lite image for it.
#   --device /dev/sdX      target card. Omit to auto-detect a removable USB disk.
#   --image FILE           use a local .img/.img.xz instead of downloading.
#   --yes                  skip the typed confirmation (scripted/unattended).
#
# Info (no flashing):
#   --list                 list removable USB disks you can write to, then exit.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAKE_FIRSTRUN="${SCRIPT_DIR}/../receiver/_tooling/first-run/make-firstrun.sh"

# ---- defaults ---------------------------------------------------------------
LOCATION_ID=""
USER_PASS=""
SSID=""
PSK=""
COUNTRY="US"
HOSTNAME_OPT=""
ARCH=64
RELEASE="bookworm"
DEVICE=""
LOCAL_IMAGE=""
ASSUME_YES=0
LIST=0
CACHE_DIR="${HOME}/.cache/tsr-images"

die() { echo "ERROR: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }

# Removable USB disks only: RM=1, USB transport, whole disk (never a partition),
# and non-empty (SIZE!=0B drops empty slots of a multi-slot card reader).
list_removable() {
  lsblk -dprno NAME,RM,TRAN,TYPE,SIZE,MODEL | awk '$2==1 && $3=="usb" && $4=="disk" && $5!="0B"'
}

# Resolve the whole disk backing the OS. On ostree/Silverblue, '/' is a synthetic
# 'composefs' mount, so the real root is '/sysroot'; fall back to '/'. Then walk
# parents (crypt → partition → disk) up to the whole disk. --nofsroot strips any
# btrfs subvolume suffix. (`|| true` everywhere so set -e doesn't trip on misses.)
system_disk() {
  local src disk
  src="$(findmnt -no SOURCE --nofsroot /sysroot 2>/dev/null || true)"
  [[ -n "$src" ]] || src="$(findmnt -no SOURCE --nofsroot / 2>/dev/null || true)"
  [[ -b "$src" ]] || { echo ""; return 0; }
  # Inverse tree (-s) walks ancestors crypt → partition → disk; -r drops the
  # tree glyphs. Take the disk-type ancestor (the whole disk to compare against).
  disk="$(lsblk -snrpo NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{print $1; exit}' || true)"
  echo "${disk:-$src}"
}

# Print the valid write targets (and the off-limits system disk) for --list.
print_devices() {
  local root_disk found
  root_disk="$(system_disk)"
  echo "Removable USB disks (valid --device targets):"
  found="$(list_removable)"
  if [[ -n "$found" ]]; then
    printf '  %-13s %-8s %-5s %s\n' DEVICE SIZE TRAN MODEL
    while read -r name _rm tran _type size model; do
      printf '  %-13s %-8s %-5s %s\n' "$name" "$size" "$tran" "$model"
    done <<<"$found"
  else
    echo "  (none found — insert a USB card reader)"
  fi
  echo
  echo "System disk (NEVER written, refused as a target): ${root_disk}"
}

# ---- args -------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --location-id) LOCATION_ID="$2"; shift 2;;
    --password)    USER_PASS="$2"; shift 2;;
    --ssid)        SSID="$2"; shift 2;;
    --psk)         PSK="$2"; shift 2;;
    --country)     COUNTRY="$2"; shift 2;;
    --hostname)    HOSTNAME_OPT="$2"; shift 2;;
    --arch)        ARCH="$2"; shift 2;;
    --release)     RELEASE="$(echo "$2" | tr '[:upper:]' '[:lower:]')"; shift 2;;
    --device)      DEVICE="$2"; shift 2;;
    --image)       LOCAL_IMAGE="$2"; shift 2;;
    --yes)         ASSUME_YES=1; shift;;
    --list)        LIST=1; shift;;
    -h|--help)     sed -n '2,54p' "$0"; exit 0;;
    *) die "unknown argument: $1 (try --help)";;
  esac
done

# --list: show the targets and exit, no other args required.
if [[ "$LIST" -eq 1 ]]; then
  need lsblk; need awk; need findmnt
  print_devices
  exit 0
fi

need dd; need xz; need lsblk; need curl; need openssl; need findmnt; need awk
[[ -x "$MAKE_FIRSTRUN" ]] || die "make-firstrun.sh not found/executable at $MAKE_FIRSTRUN"

[[ "$LOCATION_ID" =~ ^[0-9]+$ ]] || die "--location-id must be a positive integer"
# Default hostname makes a freshly-imaged receiver obvious on the LAN until it
# registers and renames itself. Only kicks in when --hostname wasn't given.
[[ -n "$HOSTNAME_OPT" ]] || HOSTNAME_OPT="new-tsr-receiver-${LOCATION_ID}"
[[ "$ARCH" == "64" || "$ARCH" == "32" ]] || die "--arch must be 64 or 32"
[[ "$RELEASE" =~ ^[a-z]+$ ]] || die "--release must be a Debian codename (e.g. bookworm, trixie)"
if [[ -n "$SSID" ]]; then
  [[ ${#PSK} -ge 8 && ${#PSK} -le 63 ]] || die "--psk must be 8..63 chars (WPA requirement)"
fi
if [[ -n "$HOSTNAME_OPT" ]]; then
  [[ "$HOSTNAME_OPT" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] \
    || die "--hostname must be a valid DNS label (letters/digits/hyphen, no leading/trailing hyphen, <=63)"
fi

# Prompt for the tsradmin password if not supplied, so it never sits in history.
if [[ -z "$USER_PASS" ]]; then
  read -rsp "tsradmin SSH password: " USER_PASS; echo
  [[ -n "$USER_PASS" ]] || die "empty password"
fi

# ---- locate / fetch the image ----------------------------------------------
if [[ -n "$LOCAL_IMAGE" ]]; then
  [[ -f "$LOCAL_IMAGE" ]] || die "image not found: $LOCAL_IMAGE"
  IMAGE="$LOCAL_IMAGE"
else
  mkdir -p "$CACHE_DIR"
  # arch token used in the path and filename: 64-bit = arm64, 32-bit = armhf.
  [[ "$ARCH" == "64" ]] && A="arm64" || A="armhf"
  # Resolve by codename rather than the moving `_latest` alias (which now points
  # at trixie). Walk the dated release folders newest-first and take the first
  # that contains a `<date>-raspios-<release>-<arch>-lite.img.xz`.
  BASE="https://downloads.raspberrypi.com/raspios_lite_${A}/images"
  echo ">> Resolving newest ${RELEASE} Lite (${A})…"
  mapfile -t REL_DIRS < <(curl -fsSL "$BASE/" \
    | grep -oE "raspios_lite_${A}-[0-9]{4}-[0-9]{2}-[0-9]{2}/" | sort -u | sort -r)
  [[ ${#REL_DIRS[@]} -gt 0 ]] || die "could not list release folders at $BASE/"
  REAL_URL=""
  for d in "${REL_DIRS[@]}"; do
    fname="$(curl -fsSL "$BASE/$d" \
      | grep -oE "[0-9]{4}-[0-9]{2}-[0-9]{2}-raspios-${RELEASE}-${A}-lite\.img\.xz" \
      | head -1 || true)"
    if [[ -n "$fname" ]]; then REAL_URL="$BASE/$d$fname"; break; fi
  done
  [[ -n "$REAL_URL" ]] || die "no ${RELEASE} Lite ${A} image found under $BASE/ (wrong codename?)"
  IMAGE="${CACHE_DIR}/$(basename "$REAL_URL")"
  if [[ -f "$IMAGE" ]]; then
    echo ">> Using cached image: $IMAGE"
  else
    echo ">> Downloading $(basename "$REAL_URL")…"
    curl -L --fail -o "${IMAGE}.part" "$REAL_URL"
    mv "${IMAGE}.part" "$IMAGE"
  fi
  if curl -sfL "${REAL_URL}.sha256" -o "${IMAGE}.sha256" 2>/dev/null; then
    echo ">> Verifying SHA256…"
    ( cd "$CACHE_DIR" && sha256sum -c --status <(awk -v f="$(basename "$IMAGE")" '{print $1"  "f}' "${IMAGE}.sha256") ) \
      && echo "   checksum OK" || die "checksum FAILED for $IMAGE"
  else
    echo "!! No .sha256 sidecar; skipping checksum verify."
  fi
fi

# ---- choose / validate the target device ------------------------------------
ROOT_DISK="$(system_disk)"

if [[ -z "$DEVICE" ]]; then
  echo ">> Scanning for removable USB disks…"
  mapfile -t CANDS < <(list_removable)
  [[ ${#CANDS[@]} -gt 0 ]] || die "no removable USB disk found — insert the card reader, or pass --device"
  if [[ ${#CANDS[@]} -eq 1 ]]; then
    DEVICE="$(awk '{print $1}' <<<"${CANDS[0]}")"
    echo "   found: ${CANDS[0]}"
  else
    echo "   multiple removable disks found — choose with --device:"
    printf '     %s\n' "${CANDS[@]}"
    exit 1
  fi
fi

[[ -b "$DEVICE" ]] || die "$DEVICE is not a block device"
[[ "$DEVICE" == "$ROOT_DISK" ]] && die "refusing: $DEVICE is your system disk ($ROOT_DISK)"
RM_FLAG="$(lsblk -dno RM "$DEVICE" | tr -d ' ')"
[[ "$RM_FLAG" == "1" ]] || die "refusing: $DEVICE is not removable (RM=$RM_FLAG)"
if lsblk -nro MOUNTPOINT "$DEVICE" | grep -q .; then
  echo "   note: $DEVICE has mounted partitions; they'll be unmounted after you confirm."
fi

echo
echo "About to ERASE and write this device:"
lsblk -o NAME,SIZE,TYPE,TRAN,RM,MODEL "$DEVICE"
echo "Image:       $IMAGE"
echo "Location id: $LOCATION_ID   User: tsradmin   Host: ${HOSTNAME_OPT}"
echo "Wi-Fi:       ${SSID:-<via tsr-wifi.txt / wired>}"
echo
if [[ "$ASSUME_YES" -ne 1 ]]; then
  read -rp "Type the device name to confirm (e.g. ${DEVICE}): " CONFIRM
  [[ "$CONFIRM" == "$DEVICE" ]] || die "confirmation mismatch; aborting"
fi

# ---- unmount any auto-mounted partitions before writing ---------------------
echo ">> Unmounting any mounted partitions on $DEVICE…"
for p in "$DEVICE"?*; do
  [[ -b "$p" ]] || continue
  if lsblk -nro MOUNTPOINT "$p" | grep -q .; then
    udisksctl unmount -b "$p" 2>/dev/null || sudo umount "$p" 2>/dev/null || true
  fi
done
if lsblk -nro MOUNTPOINT "$DEVICE" | grep -q .; then
  die "could not unmount all partitions on $DEVICE — unmount manually and retry"
fi

# ---- flash ------------------------------------------------------------------
echo ">> Writing image to $DEVICE (sudo)…"
if [[ "$IMAGE" == *.xz ]]; then
  xz -dc "$IMAGE" | sudo dd of="$DEVICE" bs=4M conv=fsync iflag=fullblock status=progress
else
  sudo dd if="$IMAGE" of="$DEVICE" bs=4M conv=fsync iflag=fullblock status=progress
fi
sudo sync

# Force the kernel to re-read the NEW partition table before we look for / mount
# the partitions. A repurposed card can leave the kernel holding the OLD table, so
# a partition node maps to stale bytes and the mount later fails with
# "wrong fs type, bad superblock". rereadpt + partprobe + settle, all tolerant
# (some are no-ops on some setups, hence `|| true`).
sudo blockdev --rereadpt "$DEVICE" 2>/dev/null || true
sudo partprobe "$DEVICE" 2>/dev/null || true
sudo udevadm settle 2>/dev/null || true

# Partition naming: mmcblk0->p1/p2, sdb->1/2.
if [[ "$DEVICE" =~ [0-9]$ ]]; then BOOT_PART="${DEVICE}p1"; ROOT_PART="${DEVICE}p2";
else BOOT_PART="${DEVICE}1"; ROOT_PART="${DEVICE}2"; fi
# Wait for the refreshed partition nodes to appear — udev can lag a beat after dd.
for _ in $(seq 1 10); do
  [[ -b "$BOOT_PART" && -b "$ROOT_PART" ]] && break
  sudo partprobe "$DEVICE" 2>/dev/null || true
  sudo udevadm settle 2>/dev/null || true
  sleep 1
done
[[ -b "$BOOT_PART" ]] || die "boot partition $BOOT_PART not found after flashing"
[[ -b "$ROOT_PART" ]] || die "root partition $ROOT_PART not found after flashing"

# ---- generate the baked first-run script ------------------------------------
echo ">> Baking firstrun.sh for location $LOCATION_ID…"
FR_TMP="$(mktemp --suffix=.sh)"
MF_ARGS=(--location-id "$LOCATION_ID" --password "$USER_PASS" -o "$FR_TMP")
if [[ -n "$SSID" ]]; then
  MF_ARGS+=(--wifi-ssid "$SSID" --wifi-psk "$PSK" --wifi-country "$COUNTRY")
fi
"$MAKE_FIRSTRUN" "${MF_ARGS[@]}" >/dev/null

# ---- write firstrun.sh + one-shot unit onto the card ------------------------
BOOT_MNT="$(mktemp -d)"; ROOT_MNT="$(mktemp -d)"
cleanup() {
  sudo umount "$BOOT_MNT" 2>/dev/null || true; rmdir "$BOOT_MNT" 2>/dev/null || true
  sudo umount "$ROOT_MNT" 2>/dev/null || true; rmdir "$ROOT_MNT" 2>/dev/null || true
  rm -f "$FR_TMP"
}
trap cleanup EXIT

# Mount with retries: even after rereadpt+settle there can be a brief window where
# the freshly-written filesystem isn't recognized yet ("bad superblock"). Retry a
# few times, re-settling between attempts, then let the real error surface.
mount_retry() {
  local part="$1" mnt="$2" i
  for i in 1 2 3 4 5; do
    sudo mount "$part" "$mnt" 2>/dev/null && return 0
    sudo partprobe "$DEVICE" 2>/dev/null || true
    sudo udevadm settle 2>/dev/null || true
    sleep 1
  done
  sudo mount "$part" "$mnt"   # final attempt — surfaces the real error if it fails
}

echo ">> Placing firstrun.sh on the boot partition…"
mount_retry "$BOOT_PART" "$BOOT_MNT"
sudo cp "$FR_TMP" "$BOOT_MNT/firstrun.sh"
sudo chmod 0755 "$BOOT_MNT/firstrun.sh" 2>/dev/null || true

# Free RAM on memory-constrained Pis by capping the GPU memory split at 64MB.
# The receiver is headless (no desktop/camera), so the GPU needs almost nothing,
# and the default split leaves a single-core 512MB Zero W short enough that the
# heavy first-run apt install (the VLC/GTK/Qt/X11 stack tsr pulls in, ~630MB
# unpacked) can swap-thrash into a hard hang mid-install. Idempotent: strip any
# existing gpu_mem line, then set it under an unconditional [all] section so no
# conditional filter ([pi4], [cm4], …) can scope it out.
echo ">> Setting gpu_mem=64 in config.txt (free RAM for the headless receiver)…"
CONFIG_TXT="$BOOT_MNT/config.txt"
if [[ -f "$CONFIG_TXT" ]]; then
  sudo sed -i '/^[[:space:]]*gpu_mem[[:space:]]*=/d' "$CONFIG_TXT"
  printf '\n[all]\ngpu_mem=64\n' | sudo tee -a "$CONFIG_TXT" >/dev/null
else
  echo "!! config.txt not found at $CONFIG_TXT; skipping gpu_mem tweak." >&2
fi

sudo umount "$BOOT_MNT"

echo ">> Installing self-disabling one-shot unit on the root partition…"
mount_retry "$ROOT_PART" "$ROOT_MNT"
# Boot FAT is mounted at /boot/firmware on Bookworm; run via bash so the FAT
# exec bit doesn't matter. ExecStartPost disables the unit so it never re-runs.
sudo tee "$ROOT_MNT/etc/systemd/system/tsr-firstrun.service" >/dev/null <<'EOF'
[Unit]
Description=TSR receiver first-run provisioning (one-shot)
# After=network.target (NOT multi-user.target): being both WantedBy= and After=
# the same target is an ordering cycle, which systemd breaks by dropping this
# unit's job — so it silently never runs. network.target is cycle-free and the
# script does its own network-wait loop anyway.
After=network.target
ConditionPathExists=/boot/firmware/firstrun.sh

[Service]
Type=oneshot
ExecStart=/bin/bash /boot/firmware/firstrun.sh
ExecStartPost=-/bin/systemctl disable tsr-firstrun.service
RemainAfterExit=no
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF
# Enable it offline (the symlink systemctl enable would create).
sudo mkdir -p "$ROOT_MNT/etc/systemd/system/multi-user.target.wants"
sudo ln -sf /etc/systemd/system/tsr-firstrun.service \
  "$ROOT_MNT/etc/systemd/system/multi-user.target.wants/tsr-firstrun.service"

# Initial hostname: write /etc/hostname and keep the 127.0.1.1 line in /etc/hosts
# in sync (so sudo doesn't warn). The receiver may rename itself later.
if [[ -n "$HOSTNAME_OPT" ]]; then
  echo ">> Setting hostname to '$HOSTNAME_OPT'…"
  echo "$HOSTNAME_OPT" | sudo tee "$ROOT_MNT/etc/hostname" >/dev/null
  if sudo grep -qE '^\s*127\.0\.1\.1\b' "$ROOT_MNT/etc/hosts" 2>/dev/null; then
    sudo sed -i "s/^\s*127\.0\.1\.1\b.*/127.0.1.1\t${HOSTNAME_OPT}/" "$ROOT_MNT/etc/hosts"
  else
    echo -e "127.0.1.1\t${HOSTNAME_OPT}" | sudo tee -a "$ROOT_MNT/etc/hosts" >/dev/null
  fi
fi

sudo umount "$ROOT_MNT"
sudo sync

echo
echo "DONE. Card is provisioned for location_id=$LOCATION_ID."
echo "Boot the Pi; first boot installs tsr, registers the venue, and enables SSH."
echo "Follow progress: pull the card and read 'tsr-firstrun.log' on the boot partition,"
echo "or once it's up:  ssh tsradmin@<pi-ip>   (journal: journalctl -u tsr-firstrun)"
