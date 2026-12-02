#!/usr/bin/env bash
# Install or update the backups of one tenant server (CHW-95).
# Usage: scripts/backup-install.sh tenants/<tenant>.yml <role> [--prod] [--no-start]
#
# Copies scripts/remote/erp-backup.sh and its systemd timer to the server, writes
# /etc/erp-backup/backup.env (no secret), the restic password and the rclone login (root only,
# sent on SSH stdin), creates the repository if needed and starts a first full backup.
# Running it again updates everything; the restic password of a server never changes.
#
# --no-start: timer off, no first backup. For a server rebuilt after a loss: its empty site must
# not be backed up before the restore, or the retention would push out the last real backups.
#
# Repository: rclone:erp-backup:<backup.drive_folder>/<tenant>-<role>, a Google Drive folder.
#
# Secrets (tenants/<tenant>.secrets.yml): backup_restic_password, backup_rclone_token (from
# rclone authorize, with rclone's own Google client). See docs/servers.md.
#
# Environment: SSH, DEPLOY_HOST, SOPS, as for scripts/deploy.sh.
set -euo pipefail

usage() { echo "usage: $0 tenants/<tenant>.yml <role> [--prod] [--no-start]" >&2; exit 2; }

tenant_file="" role="" allow_prod=0 setup_args=""
for arg in "$@"; do
	case "$arg" in
		--prod) allow_prod=1 ;;
		--no-start) setup_args="--no-start" ;;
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
folder="$(get .backup.drive_folder)"
[[ "$folder" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "backup.drive_folder: letters, digits, . _ - only" >&2; exit 1; }
shared_drive="$(get .backup.shared_drive_id)"
[[ "$shared_drive" =~ ^[A-Za-z0-9_-]*$ ]] || { echo "bad backup.shared_drive_id" >&2; exit 1; }

secrets_file="${tenant_file%.yml}.secrets.yml"
[[ "$(yq '.sops | type' "$secrets_file")" == "!!map" ]] ||
	{ echo "$secrets_file is missing or not sops-encrypted" >&2; exit 1; }
secrets_json="$("$SOPS" --decrypt --output-type json "$secrets_file")"
secret() {
	local v
	v="$(jq -r --arg k "$1" '.[$k] // ""' <<<"$secrets_json")"
	[[ -n "$v" && "$v" != *$'\n'* ]] ||
		{ echo "secret $1 is empty or has a line break (add it with sops edit $secrets_file)" >&2; exit 1; }
	printf '%s' "$v"
}
password="$(secret backup_restic_password)"
token="$(secret backup_rclone_token)"
# The tenant's own Google client, when the token was made with it (see docs/servers.md): the
# token can only be renewed by the client that made it. Empty: rclone's shared client.
own_client_id="$(jq -r '.backup_rclone_client_id // ""' <<<"$secrets_json")"
own_client_secret="$(jq -r '.backup_rclone_client_secret // ""' <<<"$secrets_json")"
unset secrets_json
[[ -n "$own_client_id" && -n "$own_client_secret" || -z "$own_client_id$own_client_secret" ]] ||
	{ echo "set both backup_rclone_client_id and backup_rclone_client_secret, or neither" >&2; exit 1; }
# What `rclone authorize` printed: the token JSON (older rclone), or a base64 code (rclone 1.56
# and later) holding {"token": "<that JSON>"}, sometimes with the client too. The client wins
# from the code when it is there, else the secrets. Empty: rclone's own client, shared by all
# rclone users and often throttled by Google. rclone.conf takes the token JSON, on one line.
client_id="" client_secret=""
if [[ "$token" != '{'* ]]; then
	b64="${token//-/+}"
	b64="${b64//_//}"
	while ((${#b64} % 4)); do b64+="="; done
	decoded="$(printf '%s' "$b64" | base64 -d 2>/dev/null)" || decoded=""
	token="$(jq -r '.token // empty' <<<"$decoded" 2>/dev/null)" || token=""
	client_id="$(jq -r '.client_id // empty' <<<"$decoded" 2>/dev/null)" || client_id=""
	client_secret="$(jq -r '.client_secret // empty' <<<"$decoded" 2>/dev/null)" || client_secret=""
	unset b64 decoded
fi
if [[ -z "$client_id" ]]; then
	client_id="$own_client_id" client_secret="$own_client_secret"
fi
unset own_client_id own_client_secret
[[ "$client_id$client_secret" =~ ^[A-Za-z0-9._-]*$ ]] || { echo "bad Google client id or secret" >&2; exit 1; }
# A real refresh token is long; a short value is a placeholder copied from an example.
refresh_re='"refresh_token":"[A-Za-z0-9/_.-]{20,}"'
token="$(jq -c . <<<"$token" 2>/dev/null)" && [[ "$token" == '{'* && "$token" =~ $refresh_re ]] ||
	{ echo "backup_rclone_token is not what rclone authorize printed (or has no refresh token)" >&2; exit 1; }

host="${DEPLOY_HOST:-}"
if [[ -z "$host" ]]; then
	command -v hcloud >/dev/null || { echo "set DEPLOY_HOST or install hcloud" >&2; exit 1; }
	host="$(hcloud --context "$(get .hcloud_context)" server ip "$server")"
fi
[[ "$host" =~ ^[A-Za-z0-9.:-]+$ ]] || { echo "bad host: $host" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp "$here/scripts/remote/erp-backup.sh" "$here/scripts/remote/backup-setup.sh" "$work/"
{
	echo "# Written by scripts/backup-install.sh. No secret here."
	printf 'TENANT=%q\nROLE=%q\nSITE=%q\nRESTIC_REPOSITORY=%q\n' \
		"$tenant" "$role" "$site" "rclone:erp-backup:$folder/$tenant-$role"
} > "$work/backup.env"

ssh_opts=(-o ConnectionAttempts=6 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
target="$admin_user@$host"
remote() { MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$SSH" "${ssh_opts[@]}" "$target" "$@"; }
staging=".erp-backup-install"

echo ">> copy the backup scripts to $target"
tar -C "$work" -cf - erp-backup.sh backup-setup.sh backup.env |
	remote "rm -rf ~/$staging && install -d -m 0700 ~/$staging && tar -C ~/$staging -xf -"

echo ">> install on $server ($role); repository rclone:erp-backup:$folder/$tenant-$role;" \
	"Google client: $([[ -n "$client_id" ]] && echo "the tenant's own" || echo "rclone's shared one (often throttled)")"
# Secrets on stdin only: the restic password, then the rclone.conf section. drive.file: rclone
# sees only the files it created, not the rest of the Drive.
{
	printf '%s\n' "$password"
	printf '[erp-backup]\ntype = drive\nscope = drive.file\ntoken = %s\n' "$token"
	[[ -n "$shared_drive" ]] && printf 'team_drive = %s\n' "$shared_drive"
	[[ -n "$client_id" ]] && printf 'client_id = %s\nclient_secret = %s\n' "$client_id" "$client_secret"
	true
} | remote "sudo bash ~/$staging/backup-setup.sh ~/$staging $setup_args && rm -rf ~/$staging"
echo ">> done. On the server: sudo erp-backup --snapshots, journalctl -u erp-backup"
