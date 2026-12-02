#!/usr/bin/env bash
# Runs ON THE SERVER every minute, as root, from erp-monitor.timer (CHW-96).
# Installed by scripts/monitor-install.sh; settings in /etc/erp-monitor/monitor.env (no secret),
# SMTP login in /etc/erp-monitor/smtp.curlrc (root only).
#
# Checks: disk, memory, load, the stack's containers, the site from the server itself, the TLS
# certificate of the domain, the backups where erp-backup is installed (CHW-95), and the public
# site of the other servers (PEERS): a server that is
# down entirely is reported by another one. One email when a check fails, again every
# REPEAT_HOURS while it stays failed, one when it is back; an email that could not be sent is
# tried again the next minute. A summary every morning shows the monitor itself is alive.
#
# erp-monitor --test-mail sends a test email; erp-monitor --summary sends the summary now.
# DRY_RUN=1 prints the emails instead; ERP_MONITOR_CONF, ERP_MONITOR_STATE, ERP_BACKUP_CONF and
# ERP_BACKUP_STATE move the files.
set -uo pipefail

conf="${ERP_MONITOR_CONF:-/etc/erp-monitor/monitor.env}"
# shellcheck source=/dev/null
. "$conf"
: "${TENANT:?}" "${ROLE:?}" "${SITE:?}" "${MAIL_FROM:?}" "${MAIL_TO:?}" "${SMTP_URL:?}"
DOMAIN="${DOMAIN:-}" PEERS="${PEERS:-}"
LOCAL_URL="${LOCAL_URL:-http://127.0.0.1:8080}" # the bound port, used when there is no domain
DISK_MAX="${DISK_MAX:-80}"            # % used on /
MEM_MIN="${MEM_MIN:-10}"              # % of memory available
REPEAT_HOURS="${REPEAT_HOURS:-6}"
CERT_DAYS="${CERT_DAYS:-14}"
PEER_MAINTENANCE_MINUTES="${PEER_MAINTENANCE_MINUTES:-30}" # a peer answering 503 (migrate)
SUMMARY_AT="${SUMMARY_AT:-0700}"      # HHMM, server time (UTC)
BACKUP_DB_HOURS="${BACKUP_DB_HOURS:-9}"     # database backups every 6 hours; a run may wait 1 h for a deploy
BACKUP_FULL_HOURS="${BACKUP_FULL_HOURS:-32}" # full backups daily at 01:00, a missed one caught up by the next run
backup_conf="${ERP_BACKUP_CONF:-/etc/erp-backup/backup.env}"
backup_state="${ERP_BACKUP_STATE:-/var/lib/erp-backup}"

stack_dir="/opt/erp/$TENANT"
state="${ERP_MONITOR_STATE:-/var/lib/erp-monitor}"
install -d -m 0700 "$state"
tag="ERP $TENANT $ROLE"
# Every Docker call has a time limit: a stuck daemon must not stop the alerts.
dc() { timeout 20 docker compose -f "$stack_dir/compose.yaml" "$@"; }

send() { # subject, body; returns non-zero when the email was not sent
	if [[ -n "${DRY_RUN:-}" ]]; then
		printf -- '--- email: %s\n%s\n' "$1" "$2"
		return 0
	fi
	local subject
	subject="=?UTF-8?B?$(printf '%s' "$1" | base64 -w0)?="
	# LF line endings here; --crlf turns them into the CRLF that SMTP requires.
	printf 'From: %s\nTo: %s\nSubject: %s\nDate: %s\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
		"$MAIL_FROM" "$MAIL_TO" "$subject" "$(date -R)" "$2" |
		curl -sS --max-time 30 --crlf --ssl-reqd --url "$SMTP_URL" -K /etc/erp-monitor/smtp.curlrc \
			--mail-from "$MAIL_FROM" --mail-rcpt "$MAIL_TO" -T - ||
		{ logger -t erp-monitor "email not sent: $1"; return 1; }
}

# result NAME OK DETAIL [FAILURES_NEEDED]: OK is 0 when the check passed.
# The state only changes once its email is sent, so a failed email is tried again.
result() {
	local name="$1" ok="$2" detail="$3" need="${4:-1}" f="$state/$1" count
	if [[ "$ok" == 0 ]]; then
		if [[ -f "$f.alerted" ]]; then
			send "[$tag] Rétabli : $name" \
				"Vérification « $name » revenue à la normale sur $(hostname), $(date -u '+%Y-%m-%d %H:%M UTC')." &&
				rm -f "$f.alerted"
		fi
		rm -f "$f.count"
		return
	fi
	count=$(($(cat "$f.count" 2>/dev/null || echo 0) + 1))
	echo "$count" > "$f.count"
	((count >= need)) || return
	if [[ ! -f "$f.alerted" ]] || (($(date +%s) - $(stat -c %Y "$f.alerted") > REPEAT_HOURS * 3600)); then
		send "[$tag] Alerte : $name" "$detail

Serveur : $(hostname), $(date -u '+%Y-%m-%d %H:%M UTC'). Échecs de suite : $count." &&
			date > "$f.alerted"
	fi
}

disk_used() { df --output=pcent / | tail -1 | tr -dc '0-9'; }
mem_available() { awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "%d", a * 100 / t}' /proc/meminfo; }
# HTTP status of /api/method/ping ("000" when nothing answers); extra arguments go to curl.
ping_status() { local url="$1"; shift; curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$@" "$url/api/method/ping"; }
# Services of the compose file not running, removed containers included; the configurator runs
# once and exits. Prints "?" when Docker does not answer.
stopped_services() {
	local expected running
	expected="$(dc config --services 2>/dev/null)" || { echo "? (Docker ne répond pas)"; return; }
	running="$(dc ps --status running --format '{{.Service}}' 2>/dev/null)" || { echo "? (Docker ne répond pas)"; return; }
	comm -23 <(grep -vx configurator <<<"$expected" | sort) <(sort <<<"$running")
}
cert_days_left() {
	local end
	end="$(echo | timeout 15 openssl s_client -servername "$DOMAIN" -connect "$DOMAIN:443" 2>/dev/null |
		openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
	[[ -n "$end" ]] && echo $((($(date -d "$end" +%s) - $(date +%s)) / 86400))
}
# A deploy holds the lock while it works. The holder is read from the kernel's lock table:
# taking the lock to test it could make a deploy starting at that moment give up.
deploying() { lslocks -n -o PATH 2>/dev/null | grep -qxF "$stack_dir/.deploy.lock"; }
# Hours since the time written in a file of erp-backup's state. Before the first good backup,
# hours since the install (backup.env written), so the first run has time to finish.
backup_age() {
	local t
	# date -d "" is today's midnight, not an error: test the file first.
	t="$(cat "$backup_state/$1" 2>/dev/null)" && [[ -n "$t" ]] && t="$(date -d "$t" +%s 2>/dev/null)" ||
		t="$(stat -c %Y "$backup_conf")"
	echo $((($(date +%s) - t) / 3600))
}
backup_line() {
	[[ -f "$backup_conf" ]] || { echo "non installée"; return; }
	local f line
	line="base $(cat "$backup_state/last-db" 2>/dev/null || echo jamais), complète $(cat "$backup_state/last-full" 2>/dev/null || echo jamais)"
	for f in error check-error; do
		[[ -f "$backup_state/$f" ]] && line+=" ; ÉCHEC : $(cat "$backup_state/$f")"
	done
	echo "$line"
}

summary() {
	local errors days stopped
	errors="$(timeout 40 docker compose -f "$stack_dir/compose.yaml" exec -T backend bench --site "$SITE" \
		execute frappe.db.count \
		--args "[\"Error Log\", {\"creation\": [\">\", \"$(date -u -d '1 day ago' '+%Y-%m-%d %H:%M:%S')\"]}]" \
		2>/dev/null | tail -1)"
	days="$([[ -n "$DOMAIN" ]] && cert_days_left)"
	stopped="$(stopped_services | paste -sd, -)"
	send "[$tag] Point du jour" "Serveur $(hostname), $(date -u '+%Y-%m-%d %H:%M UTC').

Disque utilisé : $(disk_used) %
Mémoire disponible : $(mem_available) %
Charge (5 min) : $(cut -d' ' -f2 /proc/loadavg) pour $(nproc) cœurs
Services arrêtés : ${stopped:-aucun}
Erreurs ERPNext des dernières 24 h (Error Log) : ${errors:-?}
Certificat de ${DOMAIN:-(pas de domaine)} : ${days:-?} jours restants
Dernière sauvegarde : $(backup_line)

Ce message arrive chaque matin : s'il manque, la surveillance de ce serveur ne tourne plus."
}

case "${1:-}" in
--test-mail)
	send "[$tag] Test de la surveillance" "La surveillance de $(hostname) peut envoyer des emails." ||
		{ echo "the test email was not sent: check the SMTP secrets" >&2; exit 1; }
	exit 0
	;;
--summary)
	summary
	exit 0
	;;
esac

# The quick checks first, so their alerts leave before anything slow.
used="$(disk_used)"
result disque "$((used >= DISK_MAX))" "Disque / utilisé à $used % (seuil $DISK_MAX %)."
avail="$(mem_available)"
result mémoire "$((avail < MEM_MIN))" "Mémoire disponible : $avail % (seuil $MEM_MIN %)." 5
load="$(cut -d' ' -f2 /proc/loadavg)"
result charge "$(awk -v l="$load" -v n="$(nproc)" 'BEGIN{print (l > 2 * n) ? 1 : 0}')" \
	"Charge moyenne sur 5 minutes : $load pour $(nproc) cœurs." 5

# During a deploy the containers restart: their checks wait for it to end.
if ! deploying; then
	stopped="$(stopped_services | paste -sd, -)"
	result conteneurs "$([[ -z "$stopped" ]] && echo 0 || echo 1)" "Services arrêtés : ${stopped:-aucun}." 2
	# Through the local proxy and its certificate when the site has a domain, else the bound port.
	if [[ -n "$DOMAIN" ]]; then
		local_url="https://$DOMAIN" curl_local=(--resolve "$DOMAIN:443:127.0.0.1")
	else
		local_url="$LOCAL_URL" curl_local=()
	fi
	code="$(ping_status "$local_url" "${curl_local[@]}")"
	result site "$([[ "$code" == 200 ]] && echo 0 || echo 1)" \
		"Le site $SITE ne répond pas sur $local_url depuis le serveur lui-même (/api/method/ping, HTTP $code)." 2
fi

# Backups: a failed run, or no good run for too long (a run that never started leaves no error).
if [[ -f "$backup_conf" ]]; then
	db_age="$(backup_age last-db)" full_age="$(backup_age last-full)"
	backup_ok=0
	[[ -f "$backup_state/error" || -f "$backup_state/check-error" ]] && backup_ok=1
	((db_age < BACKUP_DB_HOURS && full_age < BACKUP_FULL_HOURS)) || backup_ok=1
	result sauvegarde "$backup_ok" "Sauvegardes : $(backup_line).
Seuils : base de moins de $BACKUP_DB_HOURS h, complète de moins de $BACKUP_FULL_HOURS h. Détail : journalctl -u erp-backup"
fi

for peer in $PEERS; do
	code="$(ping_status "$peer")"
	# 503 is the maintenance mode of a migrate (the peer is being deployed): wait longer for it.
	need=2
	[[ "$code" == 503 ]] && need="$PEER_MAINTENANCE_MINUTES"
	result "autre serveur ${peer#https://}" "$([[ "$code" == 200 ]] && echo 0 || echo 1)" \
		"$peer ne répond pas depuis $(hostname) (HTTP $code ; 000 = aucune réponse, 503 = maintenance)." "$need"
done

if [[ -n "$DOMAIN" && "$(date +%M)" == 07 ]]; then
	days="$(cert_days_left)"
	result certificat "$([[ -n "$days" && "$days" -ge "$CERT_DAYS" ]] && echo 0 || echo 1)" \
		"Le certificat de $DOMAIN expire dans ${days:-?} jours (illisible si vide)."
fi

[[ "$(date +%H%M)" == "$SUMMARY_AT" ]] && summary
exit 0
