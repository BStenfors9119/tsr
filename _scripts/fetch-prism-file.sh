#!/usr/bin/env bash
# Fetch a file from the Windows prism box to this (Linux) machine.
#
# Usage:
#   ./fetch-prism-file.sh [user@]host [remote_path] [local_dest]
#
# Examples:
#   ./fetch-prism-file.sh bryan@10.24.3.7
#   ./fetch-prism-file.sh bryan@10.24.3.7 "C:/temp/cap.wav" ./cap.wav
#
# Transport: tries scp first (Windows OpenSSH server). If scp isn't possible,
# falls back to smbclient against the C$ admin share (needs samba-client;
# on Silverblue: `rpm-ostree install samba-client` or run from a toolbox).
set -euo pipefail

TARGET="${1:?usage: $0 [user@]host [remote_path] [local_dest]}"
REMOTE_PATH="${2:-C:/temp/cap.wav}"
LOCAL_DEST="${3:-./$(basename "${REMOTE_PATH//\\//}")}"

if [[ "$TARGET" == *@* ]]; then
    WIN_USER="${TARGET%%@*}"
    WIN_HOST="${TARGET##*@}"
else
    WIN_USER="${USER}"
    WIN_HOST="$TARGET"
fi

fetch_scp() {
    # Windows OpenSSH accepts forward slashes; quote the path so scp's remote
    # shell doesn't eat the colon-drive form.
    scp "${WIN_USER}@${WIN_HOST}:\"${REMOTE_PATH//\\//}\"" "$LOCAL_DEST"
}

fetch_smb() {
    command -v smbclient >/dev/null || {
        echo "smbclient not found (rpm-ostree install samba-client, or use a toolbox)" >&2
        return 1
    }
    # C:/temp/cap.wav -> share C$, path temp\cap.wav
    local path_no_drive="${REMOTE_PATH#?:}"
    local smb_path="${path_no_drive//\//\\}"
    smbclient "//${WIN_HOST}/C\$" -U "$WIN_USER" -c "get \"${smb_path}\" \"${LOCAL_DEST}\""
}

echo "Fetching ${REMOTE_PATH} from ${WIN_HOST} ..."
if fetch_scp; then
    echo "Copied via scp -> ${LOCAL_DEST}"
elif fetch_smb; then
    echo "Copied via smbclient -> ${LOCAL_DEST}"
else
    echo "Both scp and smbclient failed." >&2
    echo "On the Windows box, check: Settings > Apps > Optional Features > OpenSSH Server" >&2
    exit 1
fi

ls -lh "$LOCAL_DEST"

# Objective dropout check, if ffmpeg is available: every silence shorter than
# ~0.5s flagged below is a candidate "hiccup" gap (announcer audio has natural
# pauses, so eyeball the durations — dropouts are the suspiciously short ones).
if command -v ffmpeg >/dev/null; then
    echo
    echo "--- silencedetect (gaps >= 30ms below -45dB) ---"
    ffmpeg -hide_banner -nostats -i "$LOCAL_DEST" \
        -af silencedetect=noise=-45dB:d=0.03 -f null - 2>&1 |
        grep -E "silence_(start|end)" || echo "no silence gaps detected"
fi
