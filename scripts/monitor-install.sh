#!/usr/bin/env bash
# Install or update the monitoring of one tenant server (CHW-96).
# Usage: scripts/monitor-install.sh tenants/<tenant>.yml <role> [--prod]
#
# Copies scripts/remote/erp-monitor.sh and its systemd timer (every minute) to the server, writes
# /etc/erp-monitor/monitor.env (no secret) and /etc/erp-monitor/smtp.curlrc (the SMTP login, root
# only, sent on SSH stdin), then sends a test email. Running it again updates everything.
#
# Peers: the public site of the tenant's other roles that have a domain (stack.<role>.domain),
# so a server that is down entirely is reported by another one.
#
# Secrets (tenants/<tenant>.secrets.yml): alert_email, alert_smtp_url, alert_smtp_user,
# alert_smtp_password. See tenants/<tenant>.secrets.example.yml.
#
# Environment: SSH, DEPLOY_HOST, SOPS, as for scripts/deploy.sh.
set -euo pipefail

usage() { echo "usage: $0 tenants/<tenant>.yml <role> [--prod]" >&2; exit 2; }

tenant_file="" role="" allow_prod=0
for arg in "$@"; do
	case "$arg" in
		--prod) allow_prod=1 ;;
		-*) usage ;;
		*) if [[ -z "$tenant_file" ]]; then tenant_file="$arg"; elif [[ -z "$role" ]]; then role="$arg"; else usage; fi ;;
	esac
done
[[ -n "$tenant_file" && -n "$role" ]] || usage

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSH="${SSH:-ssh}"
SOPS="${SOPS:-sops}"
for tool in yq jq "$SOPS" "$SSH" tar; do
	command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done
[[ -f "$tenant_file" ]] || { echo "tenant file not found: $tenant_file" >&2; exit 1; }
if [[ "$role" == prod && "$allow_prod" -ne 1 ]]; then
	echo "refusing to touch prod without --prod" >&2
	exit 1
fi

get() { yq -r "$1 // \"\"" "$tenant_file"; }
tenant="$(get .tenant)"
[[ "$tenant" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || { echo "bad tenant: $tenant" >&2; exit 1; }
server="$(get ".servers.$role.name")"
[[ -n "$server" ]] || { echo "no servers.$role in $tenant_file" >&2; exit 1; }
admin_user="$(get .admin.user)"
[[ "$admin_user" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || { echo "bad admin.user: $admin_user" >&2; exit 1; }
site="$(get ".stack.$role.site")"
[[ "$site" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "no stack.$role.site" >&2; exit 1; }
domain="$(get ".stack.$role.domain")"
# Without a domain, the site is checked on its bound address (0.0.0.0 is reached on 127.0.0.1).
http_bind="$(get ".stack.$role.http_bind")"
http_bind="${http_bind:-127.0.0.1:8080}"
[[ "$http_bind" == 0.0.0.0:* ]] && http_bind="127.0.0.1:${http_bind#0.0.0.0:}"
local_url="http://$http_bind"
[[ "$local_url" =~ ^http://[A-Za-z0-9.:-]+$ ]] || { echo "bad stack.$role.http_bind: $http_bind" >&2; exit 1; }
peers="$(ROLE="$role" yq -r \
	'.stack | to_entries | .[] | select(.key != env(ROLE) and (.value | tag) == "!!map" and .value.domain) | "https://" + .value.domain' \
	"$tenant_file" | paste -sd' ' -)"
[[ "$domain$peers" =~ ^[A-Za-z0-9.:/\ -]*$ ]] || { echo "bad domain or peers: $domain $peers" >&2; exit 1; }

secrets_file="${tenant_file%.yml}.secrets.yml"
[[ "$(yq '.sops | type' "$secrets_file")" == "!!map" ]] ||
	{ echo "$secrets_file is missing or not sops-encrypted" >&2; exit 1; }
secrets_json="$("$SOPS" --decrypt --output-type json "$secrets_file")"
secret() {
	local v
	v="$(jq -r --arg k "$1" '.[$k] // ""' <<<"$secrets_json")"
	[[ -n "$v" && "$v" != *$'\n'* ]] || { echo "secret $1 is empty or has a line break (add it with sops edit $secrets_file)" >&2; exit 1; }
	printf '%s' "$v"
}
mail_to="$(secret alert_email)"
smtp_url="$(secret alert_smtp_url)"
smtp_user="$(secret alert_smtp_user)"
smtp_password="$(secret alert_smtp_password)"
unset secrets_json
[[ "$smtp_url" =~ ^smtps?://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]] || { echo "alert_smtp_url must look like smtps://smtp.example.com:465" >&2; exit 1; }
[[ "$mail_to" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || { echo "alert_email is not an email address" >&2; exit 1; }
mail_from="$smtp_user"
[[ "$mail_from" == *@* ]] || mail_from="$mail_to"

host="${DEPLOY_HOST:-}"
if [[ -z "$host" ]]; then
	command -v hcloud >/dev/null || { echo "set DEPLOY_HOST or install hcloud" >&2; exit 1; }
	host="$(hcloud --context "$(get .hcloud_context)" server ip "$server")"
fi
[[ "$host" =~ ^[A-Za-z0-9.:-]+$ ]] || { echo "bad host: $host" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp "$here/scripts/remote/erp-monitor.sh" "$here/scripts/remote/monitor-setup.sh" "$work/"
{
	echo "# Written by scripts/monitor-install.sh. No secret here."
	printf 'TENANT=%q\nROLE=%q\nSITE=%q\nDOMAIN=%q\nLOCAL_URL=%q\nPEERS=%q\nMAIL_FROM=%q\nMAIL_TO=%q\nSMTP_URL=%q\n' \
		"$tenant" "$role" "$site" "$domain" "$local_url" "$peers" "$mail_from" "$mail_to" "$smtp_url"
} > "$work/monitor.env"

ssh_opts=(-o ConnectionAttempts=6 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
target="$admin_user@$host"
remote() { MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$SSH" "${ssh_opts[@]}" "$target" "$@"; }
staging=".erp-monitor-install"

echo ">> copy the monitor to $target"
tar -C "$work" -cf - erp-monitor.sh monitor-setup.sh monitor.env |
	remote "rm -rf ~/$staging && install -d -m 0700 ~/$staging && tar -C ~/$staging -xf -"

echo ">> install on $server ($role); peers: ${peers:-none}"
# The SMTP login goes on stdin only, as one curl config line (quotes and backslashes escaped).
escaped="$(printf '%s:%s' "$smtp_user" "$smtp_password" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
printf 'user = "%s"\n' "$escaped" | remote "sudo bash ~/$staging/monitor-setup.sh ~/$staging && rm -rf ~/$staging"
echo ">> done. A test email was sent to $mail_to; logs: journalctl -u erp-monitor"
