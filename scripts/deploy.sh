#!/usr/bin/env bash
# Deploy a tenant's ERPNext stack to one of its servers (CHW-97).
# Usage: scripts/deploy.sh tenants/<tenant>.yml <role> [--prod]
#
# 1. Render the compose file (scripts/stack-config.sh) and decrypt the tenant secrets (sops).
# 2. Copy compose.yaml, stack.env and the server script to /opt/erp/<tenant> as the admin user.
# 3. On the server: write the MariaDB root password file, log in to GHCR with the pull token,
#    pull, log out, up -d; on the first run create the site and install the apps in the
#    tenant file order; then migrate. Secrets travel on SSH stdin only.
#
# With servers.<role>.snapshot_before_deploy: true, a Hetzner snapshot of the server is taken
# first (labelled erp-pre-deploy=<tenant>-<role>), and those older than 7 days are deleted (CHW-95).
#
# The prod role needs --prod.
#
# Environment:
#   SSH          ssh command, e.g. SSH=/c/Windows/System32/OpenSSH/ssh.exe to use the Windows agent
#   DEPLOY_HOST  server address; default: hcloud server ip <servers.<role>.name>
#   IMAGE_TAG    deploy this image tag instead of stack.<role>.tag
#   SOPS         sops command (default: sops)
#   SKIP_SNAPSHOT=1  no snapshot before the deploy, even where the tenant file asks for one (only 1 skips)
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
	echo "refusing to deploy to prod without --prod" >&2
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
# Checked by stack-config.sh below; empty without a domain.
domain="$(get ".stack.$role.domain")"
image="$(get .stack.image)"
registry="${image%%/*}"
registry_user="$(cut -d/ -f2 <<<"$image")"
apps="$(yq -r '[.apps[].url | sub(".*/"; "")] | join(" ")' "$tenant_file")"
apps_re='^[a-z0-9_]+( [a-z0-9_]+)*$'
[[ "$apps" =~ $apps_re ]] || { echo "bad app names: $apps" >&2; exit 1; }

# Secrets: tenants/<tenant>.secrets.yml, sops-encrypted. Never decrypted to disk.
secrets_file="${tenant_file%.yml}.secrets.yml"
[[ -f "$secrets_file" ]] || { echo "secrets file not found: $secrets_file (see README)" >&2; exit 1; }
[[ "$(yq '.sops | type' "$secrets_file")" == "!!map" ]] ||
	{ echo "$secrets_file is not sops-encrypted; encrypt it before anything else" >&2; exit 1; }
secrets_json="$("$SOPS" --decrypt --output-type json "$secrets_file")"
secret() {
	local v
	v="$(jq -r --arg k "$1" '.[$k] // ""' <<<"$secrets_json")"
	[[ -n "$v" && "$v" != *$'\n'* ]] || { echo "secret $1 is empty or has a line break" >&2; exit 1; }
	printf '%s' "$v"
}
ghcr_token="$(secret ghcr_pull_token)"
# Passwords per role: <name>_<role> when it exists, else <name>. Prod never falls back to the
# shared one, so it never runs with the test passwords.
role_secret() {
	if [[ -n "$(jq -r --arg k "$1_$role" '.[$k] // ""' <<<"$secrets_json")" ]]; then
		secret "$1_$role"
	elif [[ "$role" == prod ]]; then
		echo "secret $1_prod is required for prod" >&2
		exit 1
	else
		secret "$1"
	fi
}
db_root_password="$(role_secret db_root_password)"
admin_password="$(role_secret admin_password)"
unset secrets_json

host="${DEPLOY_HOST:-}"
if [[ -z "$host" ]]; then
	command -v hcloud >/dev/null || { echo "set DEPLOY_HOST or install hcloud" >&2; exit 1; }
	host="$(hcloud --context "$(get .hcloud_context)" server ip "$server")"
fi
[[ "$host" =~ ^[A-Za-z0-9.:-]+$ ]] || { echo "bad host: $host" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

"$here/scripts/stack-config.sh" "$tenant_file" "$role" > "$work/compose.yaml"
cp "$here/scripts/remote/deploy-on-server.sh" "$work/deploy-on-server.sh"
{
	echo "# Written by scripts/deploy.sh. No secret here."
	printf 'TENANT=%q\nROLE=%q\nSITE=%q\nDOMAIN=%q\nAPPS=%q\nREGISTRY=%q\nREGISTRY_USER=%q\n' \
		"$tenant" "$role" "$site" "$domain" "$apps" "$registry" "$registry_user"
} > "$work/stack.env"

remote_dir="/opt/erp/$tenant"
# The route to some Hetzner locations drops connections: retry the TCP connect, keep the session alive.
ssh_opts=(-o ConnectionAttempts=6 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
target="$admin_user@$host"
# Git Bash would rewrite /opt/erp/... in the remote commands given to a Windows ssh.exe.
remote() { MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$SSH" "${ssh_opts[@]}" "$target" "$@"; }

if [[ "$(get ".servers.$role.snapshot_before_deploy")" == true && "${SKIP_SNAPSHOT:-}" != 1 ]]; then
	command -v hcloud >/dev/null || { echo "hcloud is required for snapshot_before_deploy" >&2; exit 1; }
	# No snapshot for a deploy the server would refuse anyway.
	remote "[ ! -e $remote_dir/.deploy.lock ] || flock -n $remote_dir/.deploy.lock true" ||
		{ echo "another deploy is running on $server: tail -f $remote_dir/deploy.log" >&2; exit 1; }
	ctx="$(get .hcloud_context)"
	label="erp-pre-deploy=$tenant-$role"
	echo ">> snapshot of $server before the deploy (a few minutes; the server keeps running)"
	# Hetzner refuses a new image while another action holds the server (its daily backup runs in
	# the backup window): try again for about half an hour. Any other error stops at once.
	for attempt in $(seq 1 10); do
		if out="$(hcloud --context "$ctx" server create-image --type snapshot --label "$label" \
			--description "$tenant $role before deploy $(date -u '+%Y-%m-%d %H:%M UTC')" "$server" 2>&1)"; then
			echo "$out"
			break
		fi
		echo "$out" >&2
		grep -qi locked <<<"$out" || { echo "snapshot failed; SKIP_SNAPSHOT=1 deploys without one" >&2; exit 1; }
		((attempt < 10)) || { echo "server still locked after 10 tries; SKIP_SNAPSHOT=1 deploys without one" >&2; exit 1; }
		echo "server locked by another action (try $attempt/10), again in 3 minutes"
		sleep 180
	done
	# Keep 7 days of them: the daily Hetzner backups cover the longer past. Best effort: a failed
	# cleanup must not stop the deploy.
	{
		hcloud --context "$ctx" image list --type snapshot --selector "$label" -o json |
			jq -r --argjson cutoff "$(($(date +%s) - 7 * 86400))" -f "$here/scripts/old-snapshots.jq" |
			while read -r id; do
				echo "delete snapshot $id (older than 7 days)"
				hcloud --context "$ctx" image delete "$id" </dev/null
			done
	} || echo "warning: old pre-deploy snapshots not cleaned up; see hcloud image list --selector $label" >&2
fi

echo ">> copy the stack to $target:$remote_dir"
tar -C "$work" -cf - compose.yaml stack.env deploy-on-server.sh |
	remote "sudo install -d -o $admin_user -g $admin_user -m 0750 $remote_dir && tar -C $remote_dir -xf - && chmod 0600 $remote_dir/stack.env"

echo ">> deploy on $server ($role), site $site"
printf '%s\n%s\n%s\n' "$ghcr_token" "$db_root_password" "$admin_password" |
	remote "bash $remote_dir/deploy-on-server.sh"

echo ">> done. Tunnel: $SSH -L 8080:127.0.0.1:8080 $target, then http://localhost:8080"
