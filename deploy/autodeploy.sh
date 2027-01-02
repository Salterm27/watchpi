#!/bin/bash
# Pull-based auto-deploy: checks GitHub every 10 minutes (see the timer);
# if main has new commits, updates the app and restarts the service.
# Runs as root via watchpi-deploy.service — no webhooks, no exposed ports.

set -euo pipefail
REPO=/srv/apps/watchpi
BRANCH=main
APPUSER=$(stat -c %U "$REPO")   # the app runs as whoever owns its folder
[ "$APPUSER" != root ] || { echo "$REPO is owned by root; give it to the account the app should run as" >&2; exit 1; }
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

# Copy the systemd units, filling in the account's name: the repo may say
# __USER__ rather than name it. Listed by name, never by wildcard: reset --hard
# leaves untracked files, so root would also install any unit the app user
# dropped in deploy/ (an ssh.service, say). New units must be added here.
install_units() {
  local f
  for f in watchpi.service watchpi-telegram.service \
           watchpi-backup.service watchpi-backup.timer \
           watchpi-deploy.service watchpi-deploy.timer; do
    sed "s/__USER__/$APPUSER/g" "$REPO/deploy/$f" > "/etc/systemd/system/$f" || return 1
  done
}

# Put commit $1 live: code, deps, root-owned scripts, units, restart, health.
# One && chain, so any failed step (pip losing the network, say) makes the
# whole release fail and the caller rolls back. `set -e` can't do that: it
# would exit with HEAD already on the new commit, and the next run would see
# "nothing new" and never retry.
release() {
  GIT reset --quiet --hard "$1" &&
  # deps (no-op when requirements.txt unchanged)
  runuser -u "$APPUSER" -- "$REPO/venv/bin/pip" install -q -r "$REPO/requirements.txt" &&
  # refresh systemd units if the repo's copies changed
  install_units &&
  # Backup script + this script: root runs these, so they go to root-owned
  # /usr/local/sbin, never to a path the app user could swap out. Always
  # refreshed: a stale backup copy once kept re-snapshotting its own
  # snapshots for months.
  install -o root -g root -m 755 "$REPO/deploy/backup.sh" /usr/local/sbin/watchpi-backup &&
  install -o root -g root -m 755 "$REPO/deploy/autodeploy.sh" /usr/local/sbin/watchpi-autodeploy &&
  systemctl daemon-reload &&
  systemctl restart watchpi &&
  healthy
}

# optional sidecar: only if it's enabled, and NEVER gate the deploy on it —
# a broken bot must not roll back a good app
restart_bot() {
  if systemctl is-enabled --quiet watchpi-telegram 2>/dev/null; then
    systemctl restart watchpi-telegram || true
  fi
}

GIT fetch --quiet origin "$BRANCH"
LOCAL=$(GIT rev-parse HEAD)
REMOTE=$(GIT rev-parse "origin/$BRANCH")

[ "$LOCAL" = "$REMOTE" ] && exit 0   # nothing new — the common case

echo "deploying $LOCAL -> $REMOTE"
rm -f /srv/apps/backup.sh   # old location
if release "$REMOTE"; then
  restart_bot
  echo "deployed $(GIT log -1 --oneline)"
  exit 0
fi

# install or health check failed — back to the commit that was running before
echo "deploy FAILED — ROLLING BACK to $LOCAL"
if release "$LOCAL"; then
  restart_bot
  echo "ROLLED BACK to $(GIT log -1 --oneline) — retrying $REMOTE on the next run; if it keeps failing, fix it and push"
else
  echo "ROLLBACK ALSO UNHEALTHY — manual intervention needed (journalctl -u watchpi)"
fi
exit 1
