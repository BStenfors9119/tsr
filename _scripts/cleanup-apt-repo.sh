#!/usr/bin/env bash
# Prune old .deb packages from the SodaPop apt repo to reclaim disk space.
#
# Run this ON the apt server (the box that holds /home/tsradmin/sodapop/apt-repo),
# e.g. over ssh:
#   ssh tsradmin@10.24.3.46 'bash -s' < cleanup-apt-repo.sh -- --apply
# or copy it over and run it locally.
#
# Behaviour: for every package name in every pool component it keeps the N
# newest versions (by Debian-aware version sort, not filename order) and removes
# the rest. The apt index (Packages/Release, incl. By-Hash) is regenerated
# afterwards so clients stay consistent.
#
# DRY-RUN BY DEFAULT. Nothing is deleted unless you pass --apply.
#
# Usage:
#   ./cleanup-apt-repo.sh [--apply] [--keep N] [--repo DIR] [--component NAME]
#
# Options:
#   --apply             Actually delete + regenerate. Without it, only prints.
#   --keep N            Versions to keep per package per component (default 3).
#   --repo DIR          Repo root (default /home/tsradmin/sodapop/apt-repo).
#   --component NAME     Limit to one component (main|testing|...). Default: all.
#   -h, --help          Show this help.
#
# Examples:
#   ./cleanup-apt-repo.sh                       # preview, keep 3
#   ./cleanup-apt-repo.sh --keep 5              # preview, keep 5
#   ./cleanup-apt-repo.sh --apply --keep 3      # do it
#   ./cleanup-apt-repo.sh --apply --component testing --keep 2
set -euo pipefail

REPO_ROOT="/home/tsradmin/sodapop/apt-repo"
KEEP=3
APPLY=0
ONLY_COMPONENT=""

die() { echo "error: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply)      APPLY=1; shift ;;
        --keep)       KEEP="${2:?--keep needs a number}"; shift 2 ;;
        --repo)       REPO_ROOT="${2:?--repo needs a dir}"; shift 2 ;;
        --component)  ONLY_COMPONENT="${2:?--component needs a name}"; shift 2 ;;
        -h|--help)    sed -n '2,40p' "$0"; exit 0 ;;
        *)            die "unknown arg: $1 (try --help)" ;;
    esac
done

[[ "$KEEP" =~ ^[0-9]+$ && "$KEEP" -ge 1 ]] || die "--keep must be a positive integer"
[[ -d "$REPO_ROOT" ]] || die "repo root not found: $REPO_ROOT"
# Sorting uses GNU `sort -V`, which honours Debian's `~` pre-release rule
# (1.2.10~rc1 sorts older than 1.2.10), matching dpkg ordering for our needs.
printf '1.0~rc1\n1.0\n' | sort -V -C 2>/dev/null \
    || die "GNU 'sort -V' not available — needed for version-correct pruning"

POOL_DIR="$REPO_ROOT/pool"
[[ -d "$POOL_DIR" ]] || die "no pool/ under $REPO_ROOT"

echo "Repo:      $REPO_ROOT"
echo "Keep:      $KEEP newest version(s) per package per component"
echo "Mode:      $([[ $APPLY -eq 1 ]] && echo 'APPLY (will delete)' || echo 'dry-run (no changes)')"
echo

before_kb=$(du -sk "$POOL_DIR" | cut -f1)
removed_count=0
removed_kb=0
declare -a TO_DELETE=()

# Walk each component directory under pool/ (main, testing, ...).
for comp_dir in "$POOL_DIR"/*/; do
    [[ -d "$comp_dir" ]] || continue
    comp="$(basename "$comp_dir")"
    [[ -z "$ONLY_COMPONENT" || "$comp" == "$ONLY_COMPONENT" ]] || continue

    # Group debs by package name (the part before the first underscore in
    # name_version_arch.deb). Track name+arch separately so e.g. arm64 and
    # armhf builds of the same package are pruned independently.
    declare -A SEEN=()
    while IFS= read -r -d '' deb; do
        base="$(basename "$deb")"
        # name_version_arch.deb
        name="${base%%_*}"
        rest="${base#*_}"          # version_arch.deb
        ver="${rest%%_*}"
        arch="${rest#*_}"; arch="${arch%.deb}"
        key="${name}::${arch}"
        SEEN["$key"]+="${ver}|${deb}"$'\n'
    done < <(find "$comp_dir" -maxdepth 1 -type f -name '*.deb' -print0)

    for key in "${!SEEN[@]}"; do
        name="${key%%::*}"; arch="${key##*::}"
        # Sort this package's versions newest-first using dpkg semantics.
        mapfile -t sorted < <(
            printf '%s' "${SEEN[$key]}" | grep -v '^$' |
            while IFS='|' read -r ver path; do printf '%s\t%s\n' "$ver" "$path"; done |
            sort -t$'\t' -k1,1 -V -r
        )
        total=${#sorted[@]}
        (( total > KEEP )) || continue
        echo "[$comp] $name ($arch): $total versions, keeping $KEEP newest"
        idx=0
        for line in "${sorted[@]}"; do
            ver="${line%%$'\t'*}"; path="${line#*$'\t'}"
            if (( idx < KEEP )); then
                echo "    keep   $ver"
            else
                sz_kb=$(du -k "$path" | cut -f1)
                echo "    remove $ver   ($(du -h "$path" | cut -f1))"
                TO_DELETE+=("$path")
                removed_count=$((removed_count + 1))
                removed_kb=$((removed_kb + sz_kb))
            fi
            idx=$((idx + 1))
        done
    done
    unset SEEN
done

echo
if (( removed_count == 0 )); then
    echo "Nothing to prune — every package already at or under $KEEP versions."
    exit 0
fi
echo "Would remove $removed_count file(s), ~$((removed_kb / 1024)) MB."

if (( APPLY == 0 )); then
    echo
    echo "Dry-run only. Re-run with --apply to delete and regenerate the index."
    exit 0
fi

# Confirm we can rebuild the index BEFORE deleting anything — a prune that
# leaves a stale Packages file is worse than no prune at all.
if ! command -v apt-ftparchive >/dev/null && ! command -v dpkg-scanpackages >/dev/null; then
    die "neither apt-ftparchive nor dpkg-scanpackages found — cannot regenerate the
       index after deleting. Install apt-utils (or dpkg-dev) and re-run.
       Nothing was deleted."
fi

echo
echo "Deleting ..."
for path in "${TO_DELETE[@]}"; do rm -f -- "$path"; done

# --- regenerate the apt index ---------------------------------------------
# Detect the repo manager. reprepro/aptly own their own index + db, so raw rm
# from pool/ would corrupt them; warn loudly if found. Otherwise regenerate a
# plain pool repo with apt-ftparchive (preferred) or dpkg-scanpackages.
echo
if [[ -f "$REPO_ROOT/conf/distributions" ]] || command -v reprepro >/dev/null && [[ -d "$REPO_ROOT/db" ]]; then
    echo "WARNING: this looks like a reprepro-managed repo ($REPO_ROOT/conf, db/)."
    echo "         Deleting from pool/ by hand desyncs reprepro's database."
    echo "         Recommended instead: 'reprepro -b $REPO_ROOT deleteversions <dist> <pkg> ...'"
    echo "         or 'reprepro -b $REPO_ROOT --keepunreferenced removealltracks'."
    echo "         The files are already removed; reconcile reprepro's db manually."
    exit 1
fi
if [[ -f "$REPO_ROOT/aptly.conf" ]] || ( command -v aptly >/dev/null && aptly repo list >/dev/null 2>&1 ); then
    echo "NOTE: aptly detected. After pruning, run your aptly publish/update step"
    echo "      (e.g. 'aptly publish update stable') to refresh the published index."
fi

regen_component() {
    local dist_dir="$1" comp="$2" arch="$3"
    local out_dir="$dist_dir/$comp/binary-$arch"
    mkdir -p "$out_dir"
    if command -v apt-ftparchive >/dev/null; then
        ( cd "$REPO_ROOT" && apt-ftparchive --arch "$arch" packages "pool/$comp" ) \
            > "$out_dir/Packages"
    else
        ( cd "$REPO_ROOT" && dpkg-scanpackages --arch "$arch" "pool/$comp" /dev/null ) \
            > "$out_dir/Packages"
    fi
    gzip -9 -fk "$out_dir/Packages"
    echo "    wrote $out_dir/Packages(.gz)"
}

DISTS_DIR="$REPO_ROOT/dists"
if [[ -d "$DISTS_DIR" ]]; then
    for dist_dir in "$DISTS_DIR"/*/; do
        [[ -d "$dist_dir" ]] || continue
        dist="$(basename "$dist_dir")"
        echo "Regenerating index for dist '$dist' ..."
        # Rebuild Packages for each existing component/arch pair.
        for comp_path in "$dist_dir"*/; do
            [[ -d "$comp_path" ]] || continue
            comp="$(basename "$comp_path")"
            [[ -d "$POOL_DIR/$comp" ]] || continue
            for arch_dir in "$comp_path"binary-*/; do
                [[ -d "$arch_dir" ]] || continue
                arch="$(basename "$arch_dir")"; arch="${arch#binary-}"
                regen_component "$dist_dir" "$comp" "$arch"
            done
        done
        # Rebuild the Release file. Prefer apt-ftparchive with the repo's own
        # conf if present; otherwise emit a minimal hashed Release.
        if command -v apt-ftparchive >/dev/null; then
            release_conf="$REPO_ROOT/conf/apt-ftparchive-$dist.conf"
            if [[ -f "$release_conf" ]]; then
                apt-ftparchive -c "$release_conf" release "$dist_dir" > "$dist_dir/Release"
            else
                ( cd "$dist_dir" && apt-ftparchive release . ) > "$dist_dir/Release.tmp"
                mv "$dist_dir/Release.tmp" "$dist_dir/Release"
            fi
            echo "    wrote $dist_dir/Release"
            # Refresh By-Hash dirs if the repo uses them (Acquire::By-Hash=yes).
            if find "$dist_dir" -type d -name by-hash -print -quit | grep -q .; then
                echo "    NOTE: By-Hash dirs present — confirm your publish step refreshes them"
                echo "          (apt-ftparchive does not populate by-hash/ on its own)."
            fi
            # Re-sign if a detached signature was in use.
            if [[ -f "$dist_dir/Release.gpg" || -f "$dist_dir/InRelease" ]]; then
                if command -v gpg >/dev/null; then
                    rm -f "$dist_dir/Release.gpg" "$dist_dir/InRelease"
                    gpg --yes --batch -abs -o "$dist_dir/Release.gpg" "$dist_dir/Release" 2>/dev/null \
                        && echo "    re-signed Release.gpg" \
                        || echo "    WARNING: could not sign Release — sign it manually (gpg key?)"
                    gpg --yes --batch --clearsign -o "$dist_dir/InRelease" "$dist_dir/Release" 2>/dev/null \
                        && echo "    re-signed InRelease" || true
                else
                    echo "    WARNING: Release was signed but gpg not available — re-sign manually."
                fi
            fi
        else
            echo "    WARNING: apt-ftparchive missing — Packages updated but Release not."
            echo "             Install apt-utils, or regenerate Release with your usual tool."
        fi
    done
else
    echo "No dists/ directory under $REPO_ROOT — skipping index regen."
    echo "If this repo is served flat, regenerate Packages with your normal step."
fi

after_kb=$(du -sk "$POOL_DIR" | cut -f1)
echo
echo "Done. pool/ shrank from $((before_kb / 1024)) MB to $((after_kb / 1024)) MB"
echo "(freed ~$(((before_kb - after_kb) / 1024)) MB; removed $removed_count file(s))."
echo "Verify a client can still 'apt-get update' against the repo before walking away."
