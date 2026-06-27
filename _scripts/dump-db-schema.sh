#!/usr/bin/env bash
#
# dump-db-schema.sh — Dump a TSR MySQL database into tsr/_db so it can seed a
# local (minikube) MySQL instance.
#
# By default this dumps SCHEMA ONLY but *including* stored routines, triggers,
# and events — which is what the TSR backend actually depends on (every endpoint
# runs `call <proc>()`). Pass -a to also include row data.
#
# Connection details are passed as arguments (see usage). The password is never
# placed on the command line: it's written to a temp [client] defaults file with
# 0600 perms and removed on exit, so it won't leak via `ps`.
#
# Examples:
#   # schema + routines from staging, prompted for the password
#   ./_scripts/dump-db-schema.sh -h 35.197.1.149 -u TSRMgr -d tsr
#
#   # full dump (schema + data) with an inline password
#   ./_scripts/dump-db-schema.sh -h 127.0.0.1 -u root -p secret -d tsr -a
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- defaults -----------------------------------------------------------------
HOST="127.0.0.1"
PORT="3306"
USER=""
PASSWORD=""
PASSWORD_SET=0
DATABASE=""
OUT_DIR="$REPO_ROOT/_db"
WITH_DATA=0

usage() {
    cat <<EOF
Dump a TSR MySQL database (schema + stored routines by default) into _db/.

Usage: $(basename "$0") -u USER -d DATABASE [options]

Required:
  -u USER        MySQL username
  -d DATABASE    Database/schema name to dump (e.g. tsr)

Options:
  -h HOST        MySQL host             (default: ${HOST})
  -P PORT        MySQL port             (default: ${PORT})
  -p PASSWORD    MySQL password         (default: prompt securely if omitted)
  -o OUT_DIR     Output directory       (default: ${OUT_DIR})
  -a             Include row data       (default: schema + routines only)
  -?             Show this help

Output: OUT_DIR/<database>_<schema|full>.sql
The dump always includes --routines --triggers --events so the backend's
stored procedures come along.
EOF
}

# --- arg parsing --------------------------------------------------------------
while getopts ":h:P:u:p:d:o:a?" opt; do
    case "$opt" in
        h) HOST="$OPTARG" ;;
        P) PORT="$OPTARG" ;;
        u) USER="$OPTARG" ;;
        p) PASSWORD="$OPTARG"; PASSWORD_SET=1 ;;
        d) DATABASE="$OPTARG" ;;
        o) OUT_DIR="$OPTARG" ;;
        a) WITH_DATA=1 ;;
        \?) if [ "$OPTARG" = "?" ]; then usage; exit 0; fi
            echo "Error: unknown option -$OPTARG" >&2; usage; exit 2 ;;
        :)  echo "Error: option -$OPTARG requires an argument" >&2; usage; exit 2 ;;
    esac
done

# --- validation ---------------------------------------------------------------
if ! command -v mysqldump >/dev/null 2>&1; then
    echo "Error: mysqldump not found on PATH." >&2
    echo "       On Fedora: sudo dnf install mariadb   (provides mysqldump)" >&2
    exit 1
fi

if [ -z "$USER" ] || [ -z "$DATABASE" ]; then
    echo "Error: -u USER and -d DATABASE are required." >&2
    usage
    exit 2
fi

if [ "$PASSWORD_SET" -eq 0 ]; then
    read -rsp "MySQL password for ${USER}@${HOST}: " PASSWORD
    echo
fi

# --- secure credential file (keeps password out of `ps` / shell history) ------
CNF="$(mktemp)"
chmod 600 "$CNF"
trap 'rm -f "$CNF"' EXIT
cat >"$CNF" <<EOF
[client]
host=${HOST}
port=${PORT}
user=${USER}
password=${PASSWORD}
EOF

# --- dump ---------------------------------------------------------------------
mkdir -p "$OUT_DIR"

SUFFIX="schema"
[ "$WITH_DATA" -eq 1 ] && SUFFIX="full"
OUT_FILE="${OUT_DIR}/${DATABASE}_${SUFFIX}.sql"

DUMP_ARGS=(
    "--defaults-extra-file=${CNF}"
    --single-transaction      # consistent snapshot without table locks (InnoDB)
    --skip-lock-tables        # don't require LOCK TABLES privilege
    --routines                # stored procedures + functions
    --triggers
    --events
    --add-drop-table
    --databases "$DATABASE"   # emit CREATE DATABASE + USE so it self-seeds
)
[ "$WITH_DATA" -eq 0 ] && DUMP_ARGS+=( --no-data )

echo "Dumping ${SUFFIX} of '${DATABASE}' from ${HOST}:${PORT} as ${USER}..."
if mysqldump "${DUMP_ARGS[@]}" >"$OUT_FILE"; then
    echo "Wrote ${OUT_FILE} ($(du -h "$OUT_FILE" | cut -f1))"
else
    rc=$?
    echo "Error: mysqldump failed (exit ${rc}). Partial file removed." >&2
    rm -f "$OUT_FILE"
    exit "$rc"
fi
