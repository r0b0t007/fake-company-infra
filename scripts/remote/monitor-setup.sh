#!/usr/bin/env bash
# Runs ON THE SERVER as root, started by scripts/monitor-install.sh (CHW-96).
# $1: folder holding erp-monitor.sh and monitor.env. stdin: the curl config line with the SMTP login.
set -euo pipefail

src="$1"
conf=/etc/erp-monitor

install -d -m 0700 "$conf"
install -m 0755 "$src/erp-monitor.sh" /usr/local/bin/erp-monitor
install -m 0600 "$src/monitor.env" "$conf/monitor.env"
umask 077
cat > "$conf/smtp.curlrc"
[[ -s "$conf/smtp.curlrc" ]] || { echo "no SMTP login received" >&2; exit 1; }

cat > /etc/systemd/system/erp-monitor.service <<'EOF'
[Unit]
Description=ERP server checks (CHW-96)
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/erp-monitor
Nice=10
# Each slow step has its own limit (Docker 20-40 s, HTTP 15 s, email 30 s); the timer skips a
# minute while a run is still going.
TimeoutStartSec=170
EOF

cat > /etc/systemd/system/erp-monitor.timer <<'EOF'
[Unit]
Description=ERP server checks every minute (CHW-96)

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now erp-monitor.timer
/usr/local/bin/erp-monitor --test-mail
systemctl list-timers erp-monitor.timer --no-pager | head -2
