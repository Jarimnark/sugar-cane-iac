#!/usr/bin/env bash
# install-backup-cron.sh — install sugarcane-backup@<instance>.{service,timer}
# into /etc/systemd/system/ and enable the timer(s).
#
# Usage (run as root on the droplet):
#   ./install-backup-cron.sh staging
#   ./install-backup-cron.sh staging prod
#
# Assumptions:
#   - /opt/sugarcane/bin/backup.sh exists and is executable.
#   - /opt/sugarcane/<instance>/.env is the compose env file used at runtime
#     (A3 renders this from the GH secret ENV_FILE_<ENV>_B64).
#   - Ubuntu 24.04 with systemd (no cron).

set -euo pipefail

trap 'echo "[install-backup-cron.sh] ERROR on line ${LINENO}: last command exited $?" >&2' ERR

if (( EUID != 0 )); then
  echo "[install-backup-cron.sh] must run as root (writes to /etc/systemd/system)" >&2
  exit 1
fi

if (( $# == 0 )); then
  echo "usage: $0 <instance> [<instance> ...]  (e.g. $0 staging prod)" >&2
  exit 2
fi

SERVICE_PATH="/etc/systemd/system/sugarcane-backup@.service"
TIMER_PATH="/etc/systemd/system/sugarcane-backup@.timer"
BACKUP_BIN="/opt/sugarcane/bin/backup.sh"

if [[ ! -x "${BACKUP_BIN}" ]]; then
  echo "[install-backup-cron.sh] ${BACKUP_BIN} missing or not executable" >&2
  echo "    copy iac/scripts/backup.sh there and chmod +x first" >&2
  exit 1
fi

echo "[install-backup-cron.sh] writing ${SERVICE_PATH}"
cat > "${SERVICE_PATH}" <<'UNIT'
[Unit]
Description=SugarCane DB backup (%i)
Documentation=https://github.com/jarimnark/sugar-cane-service
After=docker.service network-online.target
Wants=network-online.target
ConditionPathExists=/opt/sugarcane/%i/.env
ConditionPathExists=/opt/sugarcane/bin/backup.sh

[Service]
Type=oneshot
EnvironmentFile=/opt/sugarcane/%i/.env
# Override whatever ENVIRONMENT the compose .env uses so %i wins.
Environment=ENVIRONMENT=%i
ExecStart=/opt/sugarcane/bin/backup.sh
# Hardening
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/tmp
ProtectHome=true
# Give it room: pg_dump + zstd + upload can run a while on large DBs.
TimeoutStartSec=1h

[Install]
WantedBy=multi-user.target
UNIT

echo "[install-backup-cron.sh] writing ${TIMER_PATH}"
cat > "${TIMER_PATH}" <<'UNIT'
[Unit]
Description=SugarCane DB backup timer (%i) — daily 03:00 UTC

[Timer]
OnCalendar=*-*-* 03:00:00 UTC
Persistent=true
AccuracySec=1min
Unit=sugarcane-backup@%i.service

[Install]
WantedBy=timers.target
UNIT

echo "[install-backup-cron.sh] systemctl daemon-reload"
systemctl daemon-reload

for instance in "$@"; do
  echo "[install-backup-cron.sh] enabling sugarcane-backup@${instance}.timer"
  systemctl enable --now "sugarcane-backup@${instance}.timer"
done

echo
echo "[install-backup-cron.sh] active timers:"
systemctl list-timers 'sugarcane-backup*' --all --no-pager
