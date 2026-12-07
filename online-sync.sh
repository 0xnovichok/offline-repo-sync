#!/bin/bash
#
# online-sync.sh - runs on the ONLINE server (the one with internet access)
#
#   1. refreshes the full mirror (dnf reposync), or uses a mirror that another job
#      already maintains (MIRROR_UPDATE="external")
#   2. compares it with the inventory (have.txt) written by the OFFLINE server
#   3. publishes only the missing RPMs + the repo metadata as "delta" on the share
#
# Usage:
#   ./online-sync.sh              normal run
#   DRYRUN=1 ./online-sync.sh     show what would be shipped, write nothing to the share
#
# Exit codes: 0 = ok, 1 = error, 3 = skipped because a delta is still waiting on the share
#
# Configuration: /etc/offline-repo.conf (see offline-repo.conf.example)

set -euo pipefail
export LC_ALL=C

# ---- defaults (override them in the config file) ---------------------------
REPOS="baseos"
SHARE_DIR="/share"
SHARE_MARKER=".mounted"
EXCHANGE_DIR="/share/offline-repo"
MIRROR_DIR="/srv/mirror"
MIRROR_UPDATE="builtin"          # builtin = this script runs dnf reposync, external = mirror is maintained elsewhere
REPOSYNC_OPTS="--newest-only --download-metadata --delete"
LOCK_FILE="/var/lock/offline-repo-online.lock"
# ----------------------------------------------------------------------------

CONF="${OFFLINE_REPO_CONF:-/etc/offline-repo.conf}"

log() { echo "$(date '+%F %T') $*"; }
die() { log "ERROR: $*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must be run as root"
[ -r "$CONF" ] || die "config file not found: $CONF (copy offline-repo.conf.example to $CONF)"
# shellcheck disable=SC1090
. "$CONF"

case "$MIRROR_UPDATE" in
  builtin|external) ;;
  *) die "MIRROR_UPDATE must be 'builtin' or 'external' (is '$MIRROR_UPDATE')" ;;
esac

for c in rsync sha256sum flock; do
  command -v "$c" >/dev/null 2>&1 || die "required command missing: $c"
done
if [ "$MIRROR_UPDATE" = builtin ]; then
  for r in $REPOS; do
    case "$r" in */*) die "MIRROR_UPDATE=builtin needs plain repo IDs, but '$r' is a path (use MIRROR_UPDATE=external for existing mirrors)" ;; esac
  done
  command -v dnf >/dev/null 2>&1 || die "required command missing: dnf"
  dnf reposync --help >/dev/null 2>&1 || die "dnf reposync is not available (install dnf-plugins-core)"
fi

exec 9>"$LOCK_FILE" || die "cannot create lock file $LOCK_FILE"
flock -n 9 || die "another online-sync.sh run is still active"

[ -f "$SHARE_DIR/$SHARE_MARKER" ] || die "share not mounted: $SHARE_DIR/$SHARE_MARKER not found (mount the share; create the marker once with: touch $SHARE_DIR/$SHARE_MARKER)"
mkdir -p "$MIRROR_DIR" "$EXCHANGE_DIR"

if [ -e "$EXCHANGE_DIR/delta" ] || [ -e "$EXCHANGE_DIR/delta.importing" ]; then
  log "WARNING: previous delta not imported yet ($EXCHANGE_DIR/delta*), nothing done. Run offline-import.sh on the offline server first."
  exit 3
fi

WORK="$(mktemp -d /tmp/offline-repo.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# 1. refresh the full mirror (stays on this server, never travels) ------------
if [ "$MIRROR_UPDATE" = builtin ]; then
  for r in $REPOS; do
    log "INFO: syncing repo $r"
    # shellcheck disable=SC2086
    dnf reposync --repoid="$r" --download-path="$MIRROR_DIR" $REPOSYNC_OPTS \
      || die "reposync failed for repo '$r' (check internet access, proxy and the repo ID with: dnf repolist)"
  done
else
  log "INFO: MIRROR_UPDATE=external, using the existing mirror in $MIRROR_DIR (not downloading)"
fi
for r in $REPOS; do
  [ -d "$MIRROR_DIR/$r/repodata" ] || die "no repository metadata in $MIRROR_DIR/$r/repodata (REPOS must list directories that directly contain repodata/, find them with: find $MIRROR_DIR -maxdepth 4 -type d -name repodata)"
done

# 2. delta = mirror - inventory of the offline server -------------------------
HAVE="$EXCHANGE_DIR/have.txt"
if [ -f "$HAVE" ]; then
  HAVE_SRC="$HAVE"
else
  log "WARNING: $HAVE not found, assuming the offline server has nothing yet (first run?)"
  HAVE_SRC=/dev/null
fi

( cd "$MIRROR_DIR" && find $REPOS -type f -name '*.rpm' -printf '%p %s\n' | sort ) > "$WORK/want.txt"
sort "$HAVE_SRC" > "$WORK/have.txt"
comm -23 "$WORK/want.txt" "$WORK/have.txt" > "$WORK/missing.sz"
SUMMARY="$(awk '{s+=$NF} END {printf "%d RPMs, %.2f GB", NR, s/1e9}' "$WORK/missing.sz")"
log "INFO: to ship: $SUMMARY"

if [ "${DRYRUN:-0}" = 1 ]; then
  log "INFO: dry run, nothing written to the share"
  exit 0
fi

# 3. stage delta (RPMs, then metadata, then checksums), publish atomically -----
sed 's/ [0-9]*$//' "$WORK/missing.sz" > "$WORK/missing.txt"
EXPECTED="$(wc -l < "$WORK/missing.txt")"

STAGE="$EXCHANGE_DIR/delta.tmp"
if [ -e "$EXCHANGE_DIR/delta.bad" ]; then
  log "WARNING: removing delta.bad from an earlier failed import"
fi
rm -rf "$STAGE" "$EXCHANGE_DIR/delta.bad"
mkdir -p "$STAGE"

rsync -tO --files-from="$WORK/missing.txt" "$MIRROR_DIR/" "$STAGE/" \
  || die "copying RPMs to the share failed (share full? see $STAGE)"
for r in $REPOS; do
  mkdir -p "$STAGE/$r/repodata"
  rsync -rtO "$MIRROR_DIR/$r/repodata/" "$STAGE/$r/repodata/" \
    || die "copying metadata of repo '$r' to the share failed"
done

STAGED="$(find "$STAGE" -type f -name '*.rpm' | wc -l)"
[ "$STAGED" -eq "$EXPECTED" ] || die "staged RPM count ($STAGED) does not match expected ($EXPECTED)"

( cd "$STAGE" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 -r sha256sum > SHA256SUMS )
sync
mv "$STAGE" "$EXCHANGE_DIR/delta"
log "INFO: delta published: $EXCHANGE_DIR/delta ($SUMMARY)"
