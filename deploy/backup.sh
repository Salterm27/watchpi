#!/bin/bash
# Nightly backup of all app data under /srv/apps to S3-compatible storage.
# Deduplicated + encrypted by restic: unchanged data uploads nothing.
#
# One-time setup:
#   sudo apt install restic
#   sudo mkdir -p /etc/watchpi && sudo chmod 700 /etc/watchpi
#   Put credentials in /etc/watchpi/restic.env (chmod 600):
#     export RESTIC_REPOSITORY="s3:https://<accountid>.r2.cloudflarestorage.com/pi-backup"
#     export RESTIC_PASSWORD="<long-random-passphrase — KEEP A COPY OFF THE PI>"
#     export AWS_ACCESS_KEY_ID="..."
#     export AWS_SECRET_ACCESS_KEY="..."
#   restic init   (once, with the env sourced)
#   Optional: export HEALTHCHECK_URL="https://hc-ping.com/<uuid>" in the same file.

set -euo pipefail
source /etc/watchpi/restic.env

# On any failure, tell healthchecks.io right away instead of waiting for
# the missed success ping to time out
trap '[ -n "${HEALTHCHECK_URL:-}" ] && curl -fsS --retry 3 "$HEALTHCHECK_URL/fail" > /dev/null' ERR

# 1. Consistent SQLite snapshots (never back up a live db file directly).
#    They go to a root-only staging dir, NOT next to the live db: this runs
#    as root and data/ dirs are user-writable, so a planted symlink there
#    (watchpi.db.bak -> /etc/passwd) would have root overwrite any file.
#    Layout: $SNAPDIR/<app>/<name>.db. Names that aren't plain are skipped,
#    since they end up inside a sqlite3 dot-command.
SNAPDIR=/var/backups/watchpi-snapshots
rm -rf "$SNAPDIR"
install -d -o root -g root -m 700 "$SNAPDIR"
for db in /srv/apps/*/data/*.db; do
    [ -f "$db" ] && [ ! -L "$db" ] || continue
    case "$db" in *.bak.db) continue ;; esac   # old naming-scheme leftovers
    app=$(basename "$(dirname "$(dirname "$db")")")
    name=$(basename "$db")
    if [[ ! "$app/$name" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        echo "skipping db with unusual name: $db" >&2
        continue
    fi
    install -d -m 700 "$SNAPDIR/$app"
    sqlite3 "$db" ".backup '$SNAPDIR/$app/$name'"
done

# 2. Incremental encrypted upload: the snapshots + everything else in
#    /srv/apps, minus the live db files (and their WAL/SHM sidecars) and
#    the *.db.bak snapshots older versions of this script left in data/
restic backup "$SNAPDIR" /srv/apps \
    --exclude="/srv/apps/*/venv" \
    --exclude="*.pyc" --exclude="__pycache__" \
    --exclude="/srv/apps/*/data/*.db" \
    --exclude="/srv/apps/*/data/*.db-wal" \
    --exclude="/srv/apps/*/data/*.db-shm" \
    --exclude="/srv/apps/*/data/*.db.bak"

# 3. Retention: 7 daily, 4 weekly, 6 monthly
restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune

# 4. Dead-man's-switch ping (optional)
[ -n "${HEALTHCHECK_URL:-}" ] && curl -fsS --retry 3 "$HEALTHCHECK_URL" > /dev/null

echo "backup ok $(date -Is)"
