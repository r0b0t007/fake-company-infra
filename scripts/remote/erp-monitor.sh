#!/usr/bin/env bash
# Runs ON THE SERVER every minute, as root, from erp-monitor.timer (CHW-96).
# Installed by scripts/monitor-install.sh; settings in /etc/erp-monitor/monitor.env (no secret),
# SMTP login in /etc/erp-monitor/smtp.curlrc (root only).
#
# Checks: disk, memory, load, the stack's containers, the site from the server itself, the TLS certificate
# of the domain, and the public site of the other servers (PEERS): a server that is down entirely
# is reported by another one. One email when a check fails, again every REPEAT_HOURS while it
# stays failed, one when it is back. A summary every morning shows the monitor itself is alive.
#
# erp-monitor --test-mail sends a test email; erp-monitor --summary sends the summary now.
# DRY_RUN=1 prints the emails instead; ERP_MONITOR_CONF and ERP_MONITOR_STATE move the files.
set -uo pipefail

conf="${ERP_MONITOR_CONF:-/etc/erp-monitor/monitor.env}"
# shellcheck source=/dev/null
. "$conf"
: "${TENANT:?}" "${ROLE:?}" "${SITE:?}" "${MAIL_FROM:?}" "${MAIL_TO:?}" "${SMTP_URL:?}"
DOMAIN="${DOMAIN:-}" PEERS="${PEERS:-}"
DISK_MAX="${DISK_MAX:-80}"            # % used on /
MEM_MIN="${MEM_MIN:-10}"              # % of memory available
REPEAT_HOURS="${REPEAT_HOURS:-6}"
CERT_DAYS="${CERT_DAYS:-14}"
SUMMARY_AT="${SUMMARY_AT:-0700}"      # HHMM, server time (UTC)

stack_dir="/opt/erp/$TENANT"
state="${ERP_MONITOR_STATE:-/var/lib/erp-monitor}"
install -d -m 0700 "$state"
tag="ERP $TENANT $ROLE"
dc() { docker compose -f "$stack_dir/compose.yaml" "$@"; }

send() { # subject, body
	if [[ -n "${DRY_RUN:-}" ]]; then printf -- "--- email: %s
%s
" "$1" "$2"; return 0; fi
	local subject
	subject="=?UTF-8?B?$(printf '%s' "$1" | base64 -w0)?="
	printf 'From: %s\r\nTo: %s\r\nSubject: %s\r\nDate: %s\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n%s\r\n' \
		"$MAIL_FROM" "$MAIL_TO" "$subject" "$(date -R)" "$2" |
		curl -sS --max-time 30 --ssl-reqd --url "$SMTP_URL" -K /etc/erp-monitor/smtp.curlrc \
			--mail-from "$MAIL_FROM" --mail-rcpt "$MAIL_TO" -T - ||
		{ logger -t erp-monitor "email not sent: $1"; return 1; }
}

# result NAME OK DETAIL [FAILURES_NEEDED]: OK is 0 when the check passed.
result() {
	local name="$1" ok="$2" detail="$3" need="${4:-1}" f="$state/$1" count
	if [[ "$ok" == 0 ]]; then
		if [[ -f "$f.alerted" ]]; then
			send "[$tag] Rétabli : $name" "Vérification « $name » revenue à la normale sur $(hostname), $(date -u '+%Y-%m-%d %H:%M UTC')."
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

Serveur : $(hostname), $(date -u '+%Y-%m-%d %H:%M UTC'). Échecs de suite : $count."
		date > "$f.alerted"
	fi
}

disk_used() { df --output=pcent / | tail -1 | tr -dc '0-9'; }
mem_available() { awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "%d", a * 100 / t}' /proc/meminfo; }
site_answers() { local url="$1"; shift; curl -fsS --max-time 15 "$@" "$url/api/method/ping" 2>/dev/null | grep -q pong; }
stopped_services() { # services that should run and do not; the configurator runs once and exits
	dc ps -a --format '{{.Service}} {{.State}}' 2>/dev/null | awk '$1 != "configurator" && $2 != "running" {print $1 " (" $2 ")"}'
}
cert_days_left() {
	local end
	end="$(echo | timeout 15 openssl s_client -servername "$DOMAIN" -connect "$DOMAIN:443" 2>/dev/null |
		openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
	[[ -n "$end" ]] && echo $((($(date -d "$end" +%s) - $(date +%s)) / 86400))
}

summary() {
	local errors days
	errors="$(dc exec -T backend bench --site "$SITE" execute frappe.db.count \
		--args "[\"Error Log\", {\"creation\": [\">\", \"$(date -u -d '1 day ago' '+%Y-%m-%d %H:%M:%S')\"]}]" 2>/dev/null | tail -1)"
	days="$( [[ -n "$DOMAIN" ]] && cert_days_left)"
	send "[$tag] Point du jour" "Serveur $(hostname), $(date -u '+%Y-%m-%d %H:%M UTC').

Disque utilisé : $(disk_used) %
Mémoire disponible : $(mem_available) %
Charge (5 min) : $(cut -d' ' -f2 /proc/loadavg) pour $(nproc) cœurs
Conteneurs arrêtés : $(stopped_services | paste -sd, - | sed 's/^$/aucun/')
Erreurs ERPNext des dernières 24 h (Error Log) : ${errors:-?}
Certificat de $DOMAIN : ${days:-?} jours restants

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

used="$(disk_used)"
result disque "$((used >= DISK_MAX))" "Disque / utilisé à $used % (seuil $DISK_MAX %)."
avail="$(mem_available)"
result mémoire "$((avail < MEM_MIN))" "Mémoire disponible : $avail % (seuil $MEM_MIN %)." 5
load="$(cut -d' ' -f2 /proc/loadavg)"
result charge "$(awk -v l="$load" -v n="$(nproc)" 'BEGIN{print (l > 2 * n) ? 1 : 0}')" \
	"Charge moyenne sur 5 minutes : $load pour $(nproc) cœurs." 5

# During a deploy the containers restart: their checks wait for it to end (the lock is released).
if [[ ! -e "$stack_dir/.deploy.lock" ]] || flock -n "$stack_dir/.deploy.lock" true; then
	stopped="$(stopped_services)"
	if [[ -z "$(dc ps -a -q 2>/dev/null)" ]]; then stopped="aucun conteneur"; fi
	result conteneurs "$([[ -z "$stopped" ]] && echo 0 || echo 1)" "Arrêtés : ${stopped:-aucun}." 2
	# Through the local proxy and its certificate when the site has a domain, else the bound port.
	if [[ -n "$DOMAIN" ]]; then
		local_url="https://$DOMAIN" curl_local=(--resolve "$DOMAIN:443:127.0.0.1")
	else
		local_url="http://127.0.0.1:8080" curl_local=()
	fi
	site_answers "$local_url" "${curl_local[@]}"
	result site "$?" "Le site $SITE ne répond pas sur $local_url depuis le serveur lui-même (/api/method/ping)." 2
fi

if [[ -n "$DOMAIN" && "$(date +%M)" == 07 ]]; then
	days="$(cert_days_left)"
	result certificat "$([[ -n "$days" && "$days" -ge "$CERT_DAYS" ]] && echo 0 || echo 1)" \
		"Le certificat de $DOMAIN expire dans ${days:-?} jours (illisible si vide)."
fi

for peer in $PEERS; do
	site_answers "$peer"
	result "autre serveur ${peer#https://}" "$?" "$peer ne répond pas depuis $(hostname)." 2
done

[[ "$(date +%H%M)" == "$SUMMARY_AT" ]] && summary
exit 0
