#!/usr/bin/env bash
# Render the base cloud-init for a tenant to stdout (CHW-92).
# Usage: scripts/render-cloud-init.sh tenants/<tenant>.yml > /tmp/<tenant>-cloud-init.yaml
set -euo pipefail

tenant_file="${1:?usage: $0 tenants/<tenant>.yml}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
template="$here/hosts/cloud-init/base.yaml.tmpl"

command -v yq >/dev/null || { echo "yq is required (https://github.com/mikefarah/yq)" >&2; exit 1; }

admin_user="$(yq -r '.admin.user' "$tenant_file")"
key_file="$(yq -r '.admin.ssh_public_key_file' "$tenant_file")"
swap_bytes="$(yq -r '.swap_bytes' "$tenant_file")"
key_file="${key_file/#\~/$HOME}"

[[ "$admin_user" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || { echo "bad admin.user: $admin_user" >&2; exit 1; }
[[ "$swap_bytes" =~ ^[0-9]+$ ]] || { echo "bad swap_bytes: $swap_bytes" >&2; exit 1; }
[[ -f "$key_file" ]] || { echo "public key not found: $key_file" >&2; exit 1; }

ssh_key="$(tr -d '\r\n' < "$key_file")"
[[ "$ssh_key" =~ ^ssh-(ed25519|rsa)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || { echo "not an SSH public key: $key_file" >&2; exit 1; }

# The key and user name cannot contain "|" (checked above), so it is a safe sed delimiter.
sed \
	-e "s|__ADMIN_USER__|$admin_user|g" \
	-e "s|__ADMIN_SSH_KEY__|$ssh_key|g" \
	-e "s|__SWAP_BYTES__|$swap_bytes|g" \
	"$template"
