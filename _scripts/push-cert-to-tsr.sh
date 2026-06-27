#!/bin/sh
#
# Push a renewed Let's Encrypt wildcard (fullchain + privkey) to the TSR backend
# so every receiver at that location pulls it on its next phoneHome — replacing
# the per-Pi scp. This is the pfSense ACME *post-renewal Action* (Part D of
# RECEIVER_TLS_CERT_PULL_PLAN).
#
# Runs ON the HQ pfSense box (FreeBSD /bin/sh — NOT bash). The only network it
# needs is outbound HTTPS to the public backend (api.thesportsremote.com); there
# is no inbound-to-HQ requirement.
#
# Background: RECEIVER_TLS_CERT_PULL_PLAN.md, RECEIVER_TLS_RUNBOOK.md.
#
# ── pfSense setup ───────────────────────────────────────────────────────────
#   1. Copy this file to the firewall, e.g. /root/push-cert-to-tsr.sh, and
#        chmod 700 /root/push-cert-to-tsr.sh
#   2. Put the ingest token (the backend's CERT_INGEST_TOKEN value) in a file:
#        printf '%s' '<token>' > /root/.tsr-cert-ingest-token
#        chmod 600 /root/.tsr-cert-ingest-token
#      (Keep it OUT of the action command line so it doesn't land in logs/ps.)
#   3. The ACME service exports the cert to /conf/acme/ named by the subject
#      domain: <name>.key, <name>.crt, <name>.ca, <name>.fullchain. Find the
#      exact base name with:  ls /conf/acme/
#   4. In System > Cert. Manager > ACME > the cert's "Actions List", add a
#      Shell command action that runs AFTER issue/renew:
#        /root/push-cert-to-tsr.sh <locationId> /conf/acme/<name>
#      e.g.
#        /root/push-cert-to-tsr.sh 42 /conf/acme/blue-skinny.r.sodapopsystems.com
#      One action per cert; <locationId> is that venue's backend location id.
#
# ── Usage ───────────────────────────────────────────────────────────────────
#   push-cert-to-tsr.sh <locationId> <cert-path>
#
#   <cert-path> may be (in priority order):
#     • a BASE path (no extension), e.g. /conf/acme/<name>  -> resolves
#       <base>.fullchain (or .pem/.cer, or .crt+.ca) and <base>.key. Preferred
#       for /conf/acme, which holds many certs in one flat dir.
#     • the .fullchain/.crt/.pem/.cer file itself -> base derived by stripping ext.
#     • a DIRECTORY holding ONE cert's files -> searched.
#
# ── Config (override via env) ───────────────────────────────────────────────
#   BACKEND_BASE   default https://api.thesportsremote.com/api/admin/locations
#   TOKEN_FILE     default /root/.tsr-cert-ingest-token
#   CERT_INGEST_TOKEN  the token directly (wins over TOKEN_FILE)

set -eu

BACKEND_BASE="${BACKEND_BASE:-https://api.thesportsremote.com/api/admin/locations}"
TOKEN_FILE="${TOKEN_FILE:-/root/.tsr-cert-ingest-token}"

LOCATION_ID="${1:-}"
CERT_PATH="${2:-}"

log() { echo "[push-cert-to-tsr] $*"; }
die() { echo "[push-cert-to-tsr] ERROR: $*" >&2; exit 1; }

# Temp files cleaned up on exit (synthesized fullchain, request/response bodies).
CLEANUP=""
cleanup() { [ -n "$CLEANUP" ] && rm -f $CLEANUP; return 0; }
trap cleanup EXIT INT TERM
mktemp_tracked() { t="$(mktemp /tmp/push-cert-to-tsr.XXXXXX)" || die "mktemp failed"; CLEANUP="$CLEANUP $t"; echo "$t"; }

[ -n "$LOCATION_ID" ] || die "usage: $0 <locationId> <cert-path>"
[ -n "$CERT_PATH" ]   || die "usage: $0 <locationId> <cert-path>"
case "$LOCATION_ID" in
  ''|*[!0-9]*) die "locationId must be a positive integer (got '$LOCATION_ID')" ;;
esac

# Ingest token: env wins, else the token file.
TOKEN="${CERT_INGEST_TOKEN:-}"
if [ -z "$TOKEN" ] && [ -f "$TOKEN_FILE" ]; then
  TOKEN="$(cat "$TOKEN_FILE")"
fi
[ -n "$TOKEN" ] || die "no ingest token (set CERT_INGEST_TOKEN or populate $TOKEN_FILE)"

KEY=""
FULLCHAIN=""

if [ -d "$CERT_PATH" ]; then
  # ── Directory mode: a dir holding ONE cert's files. ──
  D="$CERT_PATH"
  for f in "$D"/privkey.pem "$D"/privkey.key "$D"/*.key; do
    [ -f "$f" ] || continue
    case "$f" in *ca.key) continue ;; esac
    if grep -q "PRIVATE KEY" "$f" 2>/dev/null; then KEY="$f"; break; fi
  done
  # Prefer a combined chain; else content-sniff a leaf cert.
  for f in "$D"/*.fullchain "$D"/fullchain.cer "$D"/fullchain.pem; do
    [ -f "$f" ] && { FULLCHAIN="$f"; break; }
  done
  if [ -z "$FULLCHAIN" ]; then
    for f in "$D"/*.crt "$D"/*.cer "$D"/*.pem; do
      [ -f "$f" ] || continue
      [ "$f" = "$KEY" ] && continue
      if grep -q "BEGIN CERTIFICATE" "$f" 2>/dev/null; then
        LEAF="$f"
        # Append the CA bundle if present so we send a full chain.
        for c in "$D"/*.ca "$D"/ca.cer "$D"/ca.pem; do
          [ -f "$c" ] && { CA="$c"; break; }
        done
        if [ -n "${CA:-}" ]; then
          FULLCHAIN="$(mktemp_tracked)"; cat "$LEAF" "$CA" > "$FULLCHAIN"
        else
          FULLCHAIN="$LEAF"
        fi
        break
      fi
    done
  fi
else
  # ── Base/prefix mode (or a file path): resolve <base>.<ext>. ──
  case "$CERT_PATH" in
    *.fullchain) BASE="${CERT_PATH%.fullchain}" ;;
    *.crt)       BASE="${CERT_PATH%.crt}" ;;
    *.cer)       BASE="${CERT_PATH%.cer}" ;;
    *.pem)       BASE="${CERT_PATH%.pem}" ;;
    *.key)       BASE="${CERT_PATH%.key}" ;;
    *)           BASE="$CERT_PATH" ;;
  esac
  [ -f "$BASE.key" ] && KEY="$BASE.key"
  for f in "$BASE.fullchain" "$BASE.pem" "$BASE.cer"; do
    [ -f "$f" ] && { FULLCHAIN="$f"; break; }
  done
  # No combined chain? Build one from leaf (.crt) + CA (.ca).
  if [ -z "$FULLCHAIN" ] && [ -f "$BASE.crt" ]; then
    FULLCHAIN="$(mktemp_tracked)"
    cat "$BASE.crt" > "$FULLCHAIN"
    [ -f "$BASE.ca" ] && cat "$BASE.ca" >> "$FULLCHAIN"
  fi
fi

[ -n "$KEY" ] && [ -f "$KEY" ]             || die "no private key found for '$CERT_PATH'"
[ -n "$FULLCHAIN" ] && [ -f "$FULLCHAIN" ] || die "no fullchain certificate found for '$CERT_PATH'"
[ "$FULLCHAIN" != "$KEY" ]                 || die "fullchain and key resolved to the same file: $KEY"
grep -q "BEGIN CERTIFICATE" "$FULLCHAIN"   || die "fullchain is not a PEM certificate: $FULLCHAIN"
grep -q "PRIVATE KEY" "$KEY"               || die "private key is not a PEM key: $KEY"

log "location=$LOCATION_ID fullchain=$FULLCHAIN key=$KEY"

# base64, single line (-A). openssl is always present on pfSense. base64 output
# is JSON-safe ([A-Za-z0-9+/=]) so the JSON below needs no escaping.
FC_B64="$(openssl base64 -A -in "$FULLCHAIN")" || die "base64 of fullchain failed"
PK_B64="$(openssl base64 -A -in "$KEY")"       || die "base64 of private key failed"

# Build the body in a temp file (avoids arg-length limits and shell quoting).
BODY_FILE="$(mktemp_tracked)"
RESP_FILE="$(mktemp_tracked)"
printf '{"fullchainB64":"%s","privkeyB64":"%s"}' "$FC_B64" "$PK_B64" > "$BODY_FILE"

URL="$BACKEND_BASE/$LOCATION_ID/cert"
log "POST $URL"

# curl ships with pfSense. Don't use --fail so we can show the backend's error
# body; we check the HTTP status ourselves.
HTTP_CODE="$(
  curl --silent --show-error \
    --output "$RESP_FILE" \
    --write-out '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    --data @"$BODY_FILE" \
    "$URL"
)" || die "curl invocation failed"

RESP="$(cat "$RESP_FILE" 2>/dev/null || true)"
case "$HTTP_CODE" in
  2*) log "OK (http $HTTP_CODE): $RESP" ;;
  *)  die "backend rejected (http $HTTP_CODE): $RESP" ;;
esac
