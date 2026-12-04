#!/usr/bin/env bash
# Render the final Docker Compose file of a tenant's ERPNext stack to stdout (CHW-93).
# Usage: scripts/stack-config.sh tenants/<tenant>.yml <role> > /tmp/<tenant>-compose.yaml
#
# Built from frappe_docker (tag stack.build.frappe_docker_ref): compose.yaml with the mariadb,
# mariadb-secrets and redis overrides, then either
#   - stack.<role>.domain empty: compose.noproxy.yaml, frontend published on stack.<role>.http_bind only;
#   - stack.<role>.domain set:   compose.https.yaml, Traefik with Let's Encrypt on 80 and 443.
# With stack.<role>.docs_domain (needs a domain): scripts/compose/docs.yaml, the documentation site
# served from /opt/erp/<tenant>/docs on that domain (CHW-113, published by scripts/docs-publish.sh).
#
# The output holds no secret. The MariaDB root password is read by the db container from
# /opt/erp/<tenant>/secrets/db_root_password on the server, which scripts/deploy.sh writes.
#
# Environment:
#   IMAGE_TAG          deploy this tag instead of stack.<role>.tag (e.g. <commit>-<date>)
#   FRAPPE_DOCKER_DIR  use this frappe_docker checkout instead of the cached clone
set -euo pipefail

tenant_file="${1:?usage: $0 tenants/<tenant>.yml <role>}"
role="${2:?usage: $0 tenants/<tenant>.yml <role>}"

for tool in yq git docker; do
	command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done
[[ -f "$tenant_file" ]] || { echo "tenant file not found: $tenant_file" >&2; exit 1; }

get() { yq -r "$1 // \"\"" "$tenant_file"; }

tenant="$(get .tenant)"
[[ "$tenant" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || { echo "bad tenant: $tenant" >&2; exit 1; }
[[ "$role" =~ ^[a-z]+$ ]] || { echo "bad role: $role" >&2; exit 1; }
[[ "$(yq ".stack.$role | type" "$tenant_file")" == "!!map" ]] || { echo "no stack.$role in $tenant_file" >&2; exit 1; }

image="$(get .stack.image)"
project="$(get .stack.project)"
ref="$(get .stack.build.frappe_docker_ref)"
tag="${IMAGE_TAG:-$(get ".stack.$role.tag")}"
site="$(get ".stack.$role.site")"
http_bind="$(get ".stack.$role.http_bind")"
domain="$(get ".stack.$role.domain")"
le_email="$(get ".stack.$role.letsencrypt_email")"
docs_domain="$(get ".stack.$role.docs_domain")"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ "$image" =~ ^ghcr\.io/[a-z0-9-]+/[a-z0-9._-]+$ ]] || { echo "bad stack.image: $image" >&2; exit 1; }
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "bad stack.project: $project" >&2; exit 1; }
[[ "$ref" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad stack.build.frappe_docker_ref: $ref" >&2; exit 1; }
[[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || { echo "bad image tag: $tag" >&2; exit 1; }
[[ "$site" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "bad stack.$role.site: $site" >&2; exit 1; }

# frappe_docker at the pinned tag, cloned once into the user cache.
fd="${FRAPPE_DOCKER_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/fake-company-infra/frappe_docker-$ref}"
if [[ ! -f "$fd/compose.yaml" ]]; then
	mkdir -p "$(dirname "$fd")"
	git clone --quiet --depth 1 --branch "$ref" -c advice.detachedHead=false \
		https://github.com/frappe/frappe_docker.git "$fd" >&2
fi
if [[ -z "${FRAPPE_DOCKER_DIR:-}" ]]; then
	have="$(git -C "$fd" describe --tags --exact-match 2>/dev/null || true)"
	[[ "$have" == "$ref" ]] || { echo "$fd is at '$have', expected $ref; remove it" >&2; exit 1; }
fi

files=(-f compose.yaml -f overrides/compose.mariadb.yaml -f overrides/compose.mariadb-secrets.yaml
	-f overrides/compose.redis.yaml)

# Only the variables below reach compose: a stray DB_PASSWORD or HTTP_PUBLISH_PORT in the
# caller's shell must not change the result.
vars=(
	"CUSTOM_IMAGE=$image"
	"CUSTOM_TAG=$tag"
	"ERPNEXT_VERSION=$tag"
	# deploy.sh pulls explicitly while logged in to GHCR, then logs out: a restart must not pull.
	"PULL_POLICY=missing"
	"RESTART_POLICY=unless-stopped"
	"DB_PASSWORD_SECRETS_FILE=/opt/erp/$tenant/secrets/db_root_password"
	# Every Host header goes to this site, so http://localhost:8080 through the tunnel works.
	"FRAPPE_SITE_NAME_HEADER=$site"
)

if [[ -z "$domain" ]]; then
	[[ "$http_bind" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$ ]] ||
		{ echo "stack.$role.http_bind must be <ip>:<port>, got: $http_bind" >&2; exit 1; }
	files+=(-f overrides/compose.noproxy.yaml)
	vars+=("HTTP_PUBLISH_PORT=$http_bind")
else
	[[ "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] ||
		{ echo "bad stack.$role.domain: $domain" >&2; exit 1; }
	[[ "$le_email" =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] ||
		{ echo "stack.$role.letsencrypt_email is required with a domain" >&2; exit 1; }
	files+=(-f overrides/compose.https.yaml)
	vars+=("SITES_RULE=Host(\`$domain\`)" "LETSENCRYPT_EMAIL=$le_email")
fi
if [[ -n "$docs_domain" ]]; then
	[[ -n "$domain" ]] || { echo "stack.$role.docs_domain needs stack.$role.domain (Traefik)" >&2; exit 1; }
	[[ "$docs_domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ && "$docs_domain" != "$domain" ]] ||
		{ echo "bad stack.$role.docs_domain: $docs_domain" >&2; exit 1; }
	docs_file="$here/compose/docs.yaml"
	# docker compose on Windows needs a Windows path for a file outside frappe_docker.
	command -v cygpath >/dev/null && docs_file="$(cygpath -m "$docs_file")"
	files+=(-f "$docs_file")
	vars+=("DOCS_RULE=Host(\`$docs_domain\`)" "DOCS_ROOT=/opt/erp/$tenant/docs")
fi

cd "$fd"

# Unset every variable the selected compose files read, so only the values above count.
compose_paths=()
for ((i = 1; i < ${#files[@]}; i += 2)); do compose_paths+=("${files[i]}"); done
unset_args=()
while read -r v; do
	unset_args+=(-u "$v")
done < <(grep -ohE '\$\{[A-Z_][A-Z0-9_]*' "${compose_paths[@]}" | cut -c3- | sort -u)

empty_env="$(mktemp)"
trap 'rm -f "$empty_env"' EXIT
# Git Bash rewrites arguments and variables that look like POSIX paths (/opt/erp/... would become
# C:/Program Files/Git/opt/erp/...). Turn that off and give docker a Windows path for the env file.
if command -v cygpath >/dev/null; then
	empty_env_arg="$(cygpath -m "$empty_env")"
else
	empty_env_arg="$empty_env"
fi

# --no-path-resolution keeps the server paths (/opt/erp/..., /var/run/docker.sock) as written,
# also when this runs on Windows. An empty env file stops compose from reading a .env.
env "${unset_args[@]}" "${vars[@]}" \
	MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' MSYS2_ENV_CONV_EXCL='*' \
	docker compose --project-name "$project" --env-file "$empty_env_arg" "${files[@]}" \
	config --no-path-resolution
