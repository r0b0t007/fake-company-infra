#!/usr/bin/env bash
# Build a tenant's user guide and publish it on its docs domain (CHW-113).
# Usage: scripts/docs-publish.sh tenants/<tenant>.yml <role> [--prod] [--allow-missing-media]
#
# 1. Build docs-sites/<tenant> with docs-sites/build.py (Python 3 with jinja2 and PyYAML).
# 2. Copy the site to /opt/erp/<tenant>/docs on the server of <role>, replacing the previous one.
#    The docs service (scripts/compose/docs.yaml, added by stack-config.sh when
#    stack.<role>.docs_domain is set) serves that folder; deploy once after setting docs_domain.
# Screenshots and videos come from scripts/docs-record.sh (docs-sites/<tenant>/media, not in git).
#
# Environment: SSH, DEPLOY_HOST as for scripts/deploy.sh; PYTHON (default: python3, else python).
set -euo pipefail

usage() { echo "usage: $0 tenants/<tenant>.yml <role> [--prod] [--allow-missing-media]" >&2; exit 2; }
tenant_file="" role="" allow_prod=0 build_args=()
for arg in "$@"; do
	case "$arg" in
		--prod) allow_prod=1 ;;
		--allow-missing-media) build_args+=("$arg") ;;
		-*) usage ;;
		*) if [[ -z "$tenant_file" ]]; then tenant_file="$arg"; elif [[ -z "$role" ]]; then role="$arg"; else usage; fi ;;
	esac
done
[[ -n "$tenant_file" && -n "$role" ]] || usage
[[ "$role" != prod || "$allow_prod" -eq 1 ]] || { echo "refusing to publish to prod without --prod" >&2; exit 1; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSH="${SSH:-ssh}"
PYTHON="${PYTHON:-$(command -v python3 || command -v python)}"
for tool in yq tar "$SSH" "$PYTHON"; do
	command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done
get() { yq -r "$1 // \"\"" "$tenant_file"; }

tenant="$(get .tenant)"
[[ "$tenant" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || { echo "bad tenant: $tenant" >&2; exit 1; }
docs_domain="$(get ".stack.$role.docs_domain")"
[[ -n "$docs_domain" ]] || { echo "no stack.$role.docs_domain in $tenant_file" >&2; exit 1; }
server="$(get ".servers.$role.name")"
admin_user="$(get .admin.user)"
[[ "$admin_user" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || { echo "bad admin.user: $admin_user" >&2; exit 1; }
site_dir="$here/docs-sites/$tenant"
[[ -f "$site_dir/site.yml" ]] || { echo "no guide for $tenant: $site_dir/site.yml" >&2; exit 1; }

host="${DEPLOY_HOST:-}"
if [[ -z "$host" ]]; then
	command -v hcloud >/dev/null || { echo "set DEPLOY_HOST or install hcloud" >&2; exit 1; }
	host="$(hcloud --context "$(get .hcloud_context)" server ip "$server")"
fi
[[ "$host" =~ ^[A-Za-z0-9.:-]+$ ]] || { echo "bad host: $host" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
echo ">> build the guide"
"$PYTHON" "$here/docs-sites/build.py" "$site_dir" "$work/site" "${build_args[@]}"

remote_dir="/opt/erp/$tenant"
ssh_opts=(-o ConnectionAttempts=6 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
remote() { MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$SSH" "${ssh_opts[@]}" "$admin_user@$host" "$@"; }

echo ">> publish to https://$docs_domain ($server)"
# Unpack next to the served folder, then swap the contents in one step: the docs container keeps
# its bind mount on $remote_dir/docs, so the folder itself stays and only its files change.
tar -C "$work/site" -cf - . | remote "set -e
	grep -q '^  docs:' $remote_dir/compose.yaml || { echo 'no docs service: run scripts/deploy.sh after setting docs_domain' >&2; exit 1; }
	rm -rf $remote_dir/docs.new && install -d -m 0755 $remote_dir/docs.new
	tar -C $remote_dir/docs.new -xf -
	find $remote_dir/docs.new -type d -exec chmod 0755 {} + && find $remote_dir/docs.new -type f -exec chmod 0644 {} +
	install -d -m 0755 $remote_dir/docs
	find $remote_dir/docs -mindepth 1 -maxdepth 1 -exec rm -rf {} +
	mv $remote_dir/docs.new/* $remote_dir/docs/ && rmdir $remote_dir/docs.new
	docker compose -f $remote_dir/compose.yaml up -d docs >/dev/null 2>&1 || true"
code="$(curl -s -o /dev/null -w '%{http_code}' "https://$docs_domain/" || true)"
echo ">> done: https://$docs_domain answers $code"
