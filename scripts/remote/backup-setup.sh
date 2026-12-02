#!/usr/bin/env bash
# Runs ON THE SERVER as root, started by scripts/backup-install.sh (CHW-95).
# $1: folder holding erp-backup.sh and backup.env. $2: --no-start to leave the timer off and take
# no first backup (a server rebuilt after a loss: restore first, see docs/servers.md).
# stdin, one value per line: restic password, then the rclone.conf section (several lines).
set -euo pipefail

src="$1" start=1
[[ "${2:-}" == --no-start ]] && start=0
conf=/etc/erp-backup

# Read the secrets first: nothing else may read this stdin (apt-get, docker compose exec do).
umask 077
install -d -m 0700 "$conf" /var/lib/erp-backup /var/cache/erp-backup
IFS= read -r password
[[ -n "$password" ]] || { echo "no restic password received" >&2; exit 1; }
cat > "$conf/rclone.conf.new"
grep -q '^token = {' "$conf/rclone.conf.new" || { echo "no rclone token received" >&2; exit 1; }
exec </dev/null

if [[ -f "$conf/restic-password" ]]; then
	# The repository stays encrypted with its first password: a new one would lock it out.
	[[ "$(cat "$conf/restic-password")" == "$password" ]] ||
		{ echo "backup_restic_password in sops differs from the one on the server; not changing it" >&2; exit 1; }
else
	printf '%s\n' "$password" > "$conf/restic-password"
fi
unset password
# rclone writes the refreshed Google token back into this file.
mv "$conf/rclone.conf.new" "$conf/rclone.conf"
# Back to the usual mask: apt and the packages must not create root-only files.
umask 022

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq restic rclone >/dev/null
restic version
rclone version | head -1
install -m 0755 "$src/erp-backup.sh" /usr/local/bin/erp-backup
install -m 0600 "$src/backup.env" "$conf/backup.env"

# A token made with another Google client than the one in rclone.conf works for its first hour,
# then cannot be renewed: renew it now, on a copy marked expired, to find out at install time.
check="$(mktemp)"
sed -E 's/"expiry":"[^"]*"/"expiry":"2000-01-01T00:00:00Z"/' "$conf/rclone.conf" > "$check"
if ! RCLONE_CONFIG="$check" timeout 120 rclone lsd erp-backup: >/dev/null 2>"$check.err"; then
	reason="$(grep -oE 'unauthorized_client|invalid_grant|invalid_client|rateLimitExceeded' "$check.err" | head -1)"
	rm -f "$check" "$check.err"
	echo "the Google token could not be renewed (${reason:-see rclone}): it was made with another" \
		"client than backup_rclone_client_id, or it was revoked" >&2
	exit 1
fi
rm -f "$check" "$check.err"
echo ">> Google token renewal OK"

cat > /etc/systemd/system/erp-backup.service <<'EOF'
[Unit]
Description=ERP backup to the restic repository (CHW-95)
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/erp-backup
Nice=10
IOSchedulingClass=idle
# The first full backup sends every file.
TimeoutStartSec=8h
EOF

cat > /etc/systemd/system/erp-backup.timer <<'EOF'
[Unit]
Description=ERP backups at 01, 07, 13 and 19 UTC (CHW-95)

[Timer]
OnCalendar=*-*-* 01,07,13,19:00:00 UTC
# A run missed while the server was off starts at boot.
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
/usr/local/bin/erp-backup --init
if ((start == 0)); then
	systemctl disable --now erp-backup.timer 2>/dev/null || true
	echo ">> timer left off. After the restore: sudo systemctl enable --now erp-backup.timer"
	exit 0
fi
systemctl enable --now erp-backup.timer
# The first run is a full one (no full backup yet). It runs under systemd, not this SSH
# session: sending every file the first time can take long, and the session may drop.
systemctl start --no-block erp-backup.service
echo ">> backup run started (full when there is none from the last 25 h): journalctl -fu erp-backup"
systemctl list-timers erp-backup.timer --no-pager | head -2
