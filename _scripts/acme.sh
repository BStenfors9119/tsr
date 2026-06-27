#!/usr/bin/env bash
#
# Issue a per-location Let's Encrypt wildcard cert for TSR receivers via
# Cloudflare DNS-01, and install it to a stable path for scp'ing to the Pis.
#
# Run this on the HQ ACME host (your laptop). It needs outbound internet to
# Cloudflare + Let's Encrypt, but NO route to the venue LAN. One wildcard
# (*.<location>.r.sodapopsystems.com) covers every receiver at that location.
#
# Background: RECEIVER_TLS_RUNBOOK.md (Step 2), RECEIVER_TLS_PLAN.md (Phase 2).
#
# Usage:
#   ./acme.sh -l blue-skinny -t <cf-token> -a <cf-account-id>
#   CF_Token=... CF_Account_ID=... ./acme.sh -l blue-skinny
#
# Flags:
#   -l, --location SLUG     location slug, e.g. blue-skinny           (required)
#   -t, --cf-token TOKEN    Cloudflare scoped API token   (or env CF_Token)
#   -a, --cf-account ID     Cloudflare account id         (or env CF_Account_ID)
#       --email ADDR        ACME account email     (default: admin@sodapopsystems.com)
#       --domain-base BASE  zone suffix            (default: r.sodapopsystems.com)
#       --cert-dir DIR      install root           (default: /etc/tsr-certs)
#   -h, --help              show this help
#
# Security note: passing the token via -t puts it in your shell history and
# `ps` output. Prefer exporting CF_Token / CF_Account_ID in the environment.

set -euo pipefail

LOCATION=""
CF_TOKEN="${CF_Token:-}"
CF_ACCOUNT="${CF_Account_ID:-}"
EMAIL="admin@sodapopsystems.com"
DOMAIN_BASE="r.sodapopsystems.com"
CERT_DIR="/etc/tsr-certs"

die() { echo "error: $*" >&2; exit 1; }

usage() { awk 'NR>1{ if(/^#/){sub(/^# ?/,"");print} else exit }' "$0"; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -l|--location)    LOCATION="${2:?}"; shift 2 ;;
    -t|--cf-token)    CF_TOKEN="${2:?}"; shift 2 ;;
    -a|--cf-account)  CF_ACCOUNT="${2:?}"; shift 2 ;;
    --email)          EMAIL="${2:?}"; shift 2 ;;
    --domain-base)    DOMAIN_BASE="${2:?}"; shift 2 ;;
    --cert-dir)       CERT_DIR="${2:?}"; shift 2 ;;
    -h|--help)        usage 0 ;;
    *)                die "unknown argument: $1 (try --help)" ;;
  esac
done

[[ -n "$LOCATION" ]]   || die "missing --location (try --help)"
[[ -n "$CF_TOKEN" ]]   || die "missing Cloudflare token (set CF_Token or pass -t)"
[[ -n "$CF_ACCOUNT" ]] || die "missing Cloudflare account id (set CF_Account_ID or pass -a)"

# DNS labels: lowercase letters/digits/hyphens, no leading/trailing hyphen.
[[ "$LOCATION" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
  || die "invalid location slug '$LOCATION' (use lowercase letters, digits, hyphens)"

WILDCARD="*.${LOCATION}.${DOMAIN_BASE}"
DEST="${CERT_DIR}/${LOCATION}"
ACME="${HOME}/.acme.sh/acme.sh"

# Cloudflare creds for the dns_cf plugin.
export CF_Token="$CF_TOKEN"
export CF_Account_ID="$CF_ACCOUNT"

echo ">> issuing ${WILDCARD}  ->  ${DEST}/"

# one-time install of acme.sh (skip if already present)
if [[ ! -x "$ACME" ]]; then
  echo ">> installing acme.sh"
  curl https://get.acme.sh | sh -s "email=${EMAIL}"
fi

# issue the per-location wildcard (DNS-01 via Cloudflare; wildcards require DNS-01)
"$ACME" --issue --dns dns_cf \
  -d "$WILDCARD" \
  --keylength ec-256 \
  --server letsencrypt

# make the install path writable by this user so --install-cert needs no sudo
if [[ ! -d "$DEST" ]]; then
  if mkdir -p "$DEST" 2>/dev/null; then :; else
    sudo mkdir -p "$DEST"
    sudo chown "$(id -un):$(id -gn)" "$DEST"
  fi
fi

# install to a stable path the receiver will read (--ecc because it's an EC key)
"$ACME" --install-cert -d "$WILDCARD" --ecc \
  --fullchain-file "${DEST}/fullchain.pem" \
  --key-file       "${DEST}/privkey.pem"

chmod 600 "${DEST}/privkey.pem"

echo ">> done. cert + key for ${LOCATION}:"
echo "     ${DEST}/fullchain.pem"
echo "     ${DEST}/privkey.pem"
echo ">> next: scp BOTH files to each Pi at ${LOCATION}, e.g.:"
echo "     scp ${DEST}/{fullchain.pem,privkey.pem} pi@<receiver-ip>:/etc/tsr-certs/${LOCATION}/"
