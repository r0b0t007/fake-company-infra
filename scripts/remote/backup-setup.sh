#!/usr/bin/env bash
# Runs ON THE SERVER as root, started by scripts/backup-install.sh (CHW-95).
# $1: folder holding erp-backup.sh and backup.env.
# stdin, one value per line: restic password, then the rclone.conf section (several lines).
set -euo pipefail

src="$1"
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

DEBIAN_FRONTEND=noninteractive apt-get install -y -qq restic rclone >/dev/null
restic version
rclone version | head -1
install -m 0755 "$src/erp-backup.sh" /usr/local/bin/erp-backup
install -m 0600 "$src/backup.env" "$conf/backup.env"
umask 022

cat > /etc/systemd/system/erp-backup.service <<'EOF'
[Unit]
Description=ERP backup to the restic repository (CHW-95)
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/erp-backup
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=3h
EOF

cat > /etc/systemd/system/erp-backup.timer <<'EOF'
[Unit]
Description=ERP backups at 01, 07, 13 and 19 UTC (CHW-95)

[Timer]
OnCalendar=*-*-* 01,07,13,19:00:00
# A run missed while the server was off starts at boot.
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now erp-backup.timer
/usr/local/bin/erp-backup --init
echo ">> first full backup"
/usr/local/bin/erp-backup --full
/usr/local/bin/erp-backup --snapshots
systemctl list-timers erp-backup.timer --no-pager | head -2
