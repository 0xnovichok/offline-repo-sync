#!/bin/bash
#
# offline-import.sh - runs on the OFFLINE server (no internet access)
#
#   1. if a delta is waiting on the share: verify its checksums and import it
#      (RPMs first, metadata last)
#   2. write the inventory (have.txt) for the next online run
#   3. check that every package listed in the repo metadata really exists on disk
#
# It is safe to run at any time. Without a delta it only refreshes the inventory
# and runs the check.
#
# Exit codes: 0 = ok, 1 = error, 2 = repository inconsistent (do NOT run dnf upgrade)
#
# Configuration: /etc/offline-repo.conf (see offline-repo.conf.example)

set -euo pipefail
export LC_ALL=C

# ---- defaults (override them in the config file) ---------------------------
REPOS="baseos"
SHARE_DIR="/share"
SHARE_MARKER=".mounted"
EXCHANGE_DIR="/share/offline-repo"
LOCAL_REPO_DIR="/var/local-repo"
LOCAL_REPO_PREFIX="local-"
OFFLINE_LOCK_FILE="/var/lock/offline-repo-offline.lock"
# ----------------------------------------------------------------------------

CONF="${OFFLINE_REPO_CONF:-/etc/offline-repo.conf}"

log() { echo "$(date '+%F %T') $*"; }
die() { log "ERROR: $*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "must be run as root"
[ -r "$CONF" ] || die "config file not found: $CONF (copy offline-repo.conf.example to $CONF)"
# shellcheck disable=SC1090
. "$CONF"

for c in dnf rsync sha256sum flock; do
  command -v "$c" >/dev/null 2>&1 || die "required command missing: $c"
done

exec 9>"$OFFLINE_LOCK_FILE" || die "cannot create lock file $OFFLINE_LOCK_FILE"
flock -n 9 || die "another offline-import.sh run is still active"

[ -f "$SHARE_DIR/$SHARE_MARKER" ] || die "share not mounted: $SHARE_DIR/$SHARE_MARKER not found (mount the share first)"
mkdir -p "$EXCHANGE_DIR"
for r in $REPOS; do mkdir -p "$LOCAL_REPO_DIR/$r"; done

# 1. import a waiting delta ---------------------------------------------------
D="$EXCHANGE_DIR/delta.importing"
if [ -d "$EXCHANGE_DIR/delta" ]; then
  [ ! -e "$D" ] || die "both delta and delta.importing exist in $EXCHANGE_DIR; clean up manually"
  mv "$EXCHANGE_DIR/delta" "$D"
elif [ -d "$D" ]; then
  log "WARNING: leftover delta.importing found (earlier import was interrupted), resuming"
fi

if [ -d "$D" ]; then
  log "INFO: verifying checksums"
  if ! ( cd "$D" && sha256sum -c --quiet SHA256SUMS ); then
    rm -rf "$EXCHANGE_DIR/delta.bad"
    mv "$D" "$EXCHANGE_DIR/delta.bad"
    die "CHECKSUM ERROR: delta is damaged, NOT imported (moved to $EXCHANGE_DIR/delta.bad). Run online-sync.sh again."
  fi

  log "INFO: importing RPMs"
  rsync -rtO --exclude='repodata/' --exclude=SHA256SUMS "$D/" "$LOCAL_REPO_DIR/" \
    || die "import of RPMs failed (disk full? permissions?), metadata NOT updated"

  log "INFO: importing metadata"
  for r in $REPOS; do
    mkdir -p "$LOCAL_REPO_DIR/$r/repodata"
    rsync -rtO --delete "$D/$r/repodata/" "$LOCAL_REPO_DIR/$r/repodata/" \
      || die "metadata import failed for repo '$r' (is REPOS identical on both servers?)"
  done
  rm -rf "$D"
  log "INFO: delta imported"
else
  log "INFO: no delta on the share, only refreshing inventory and check"
fi
restorecon -R "$LOCAL_REPO_DIR" 2>/dev/null || true

# 2. inventory for the next online run (written atomically) -------------------
( cd "$LOCAL_REPO_DIR" && find $REPOS -type f -name '*.rpm' -printf '%p %s\n' | sort ) > "$EXCHANGE_DIR/have.txt.tmp"
mv "$EXCHANGE_DIR/have.txt.tmp" "$EXCHANGE_DIR/have.txt"
log "INFO: inventory written: $(wc -l < "$EXCHANGE_DIR/have.txt") RPMs"

# 3. consistency check --------------------------------------------------------
dnf clean all >/dev/null 2>&1 || true
problems=0
for r in $REPOS; do
  id="${LOCAL_REPO_PREFIX}${r}"
  if ! dnf --repo="$id" makecache >/dev/null 2>&1; then
    log "ERROR: dnf cannot read repo '$id' (check /etc/yum.repos.d/local.repo and $LOCAL_REPO_DIR/$r/repodata)"
    problems=$((problems + 1))
    continue
  fi
  total=0
  while IFS= read -r f; do
    total=$((total + 1))
    if [ ! -f "$f" ]; then
      log "ERROR: MISSING: $f"
      problems=$((problems + 1))
    fi
  done < <(dnf --repo="$id" repoquery --latest-limit=1 --location 2>/dev/null | sed 's|^file://||')
  if [ "$total" -eq 0 ]; then
    log "ERROR: repo '$id' lists no packages"
    problems=$((problems + 1))
  else
    log "INFO: repo '$id': $total packages checked"
  fi
done

if [ "$problems" -gt 0 ]; then
  log "ERROR: $problems problem(s) found, do NOT run dnf upgrade yet. Run online-sync.sh again, then this script."
  exit 2
fi
log "OK: repository is consistent, ready for: dnf upgrade"
