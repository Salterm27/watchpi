#!/bin/bash
# Pull-based auto-deploy: checks GitHub every 10 minutes (see the timer);
# if main has new commits, updates the app and restarts the service.
# Runs as root via watchpi-deploy.service — no webhooks, no exposed ports.

set -euo pipefail
REPO=/srv/apps/watchpi
BRANCH=main
APPUSER=sebas
PORT=8001   # keep in sync with WATCHPI_PORT in deploy/watchpi.service

# service must answer /api/health within ~20s of a restart
healthy() {
  for _ in $(seq 1 10); do
    if curl -sf "http://localhost:$PORT/api/health" >/dev/null; then return 0; fi
    sleep 2
  done
  return 1
}

# run git as the repo owner — root running git in a user-owned repo trips
# git's "dubious ownership" safety check
GIT() { runuser -u "$APPUSER" -- git -C "$REPO" "$@"; }

GIT fetch --quiet origin "$BRANCH"
LOCAL=$(GIT rev-parse HEAD)
REMOTE=$(GIT rev-parse "origin/$BRANCH")

[ "$LOCAL" = "$REMOTE" ] && exit 0   # nothing new — the common case

PIP() { runuser -u "$APPUSER" -- "$REPO/venv/bin/pip" install -q -r "$REPO/requirements.txt"; }

# back to the commit that was running before, then exit 1
rollback() {
    echo "$1 — ROLLING BACK to $LOCAL"
    GIT reset --hard "$LOCAL"
    PIP || echo "pip failed during rollback too"
    cp "$REPO/deploy/watchpi.service" /etc/systemd/system/
    systemctl daemon-reload
    systemctl restart watchpi
    if healthy; then
      echo "ROLLED BACK to $(GIT log -1 --oneline) — fix $REMOTE and push again"
    else
      echo "ROLLBACK ALSO UNHEALTHY — manual intervention needed (journalctl -u watchpi)"
    fi
    exit 1
}

echo "deploying $LOCAL -> $REMOTE"
GIT reset --hard "origin/$BRANCH"

# deps: requirements.txt pins exact versions, so this upgrades whenever a
# pin changes. If it fails (PyPI/piwheels down, missing wheel) roll back
# right away: left as-is, HEAD would already equal origin/main and every
# later run would exit "nothing new" without ever retrying.
PIP || rollback "pip install FAILED"

# refresh systemd units if the repo's copies changed
cp "$REPO/deploy/watchpi.service" /etc/systemd/system/
cp "$REPO/deploy/watchpi-telegram.service" /etc/systemd/system/
# backup script + units live outside the repo; a stale copy once kept
# re-snapshotting its own snapshots for months, so always refresh them.
# Root runs these, so they go to root-owned /usr/local/sbin, never to a
# path the app user could swap out (as the old /srv/apps/backup.sh could be).
install -o root -g root -m 755 "$REPO/deploy/backup.sh" /usr/local/sbin/watchpi-backup
cp "$REPO/deploy/watchpi-backup.service" "$REPO/deploy/watchpi-backup.timer" /etc/systemd/system/
rm -f /srv/apps/backup.sh   # old location
# same for this script: the deploy unit runs the root-owned copy
install -o root -g root -m 755 "$REPO/deploy/autodeploy.sh" /usr/local/sbin/watchpi-autodeploy
cp "$REPO/deploy/watchpi-deploy.service" "$REPO/deploy/watchpi-deploy.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl restart watchpi
# optional sidecar: only if it's enabled, and NEVER gate the deploy on it —
# a broken bot must not roll back a good app
systemctl is-enabled --quiet watchpi-telegram 2>/dev/null && \
  systemctl restart watchpi-telegram || true

if healthy; then
  echo "deployed $(GIT log -1 --oneline)"
  exit 0
fi

rollback "health check FAILED after deploy"
