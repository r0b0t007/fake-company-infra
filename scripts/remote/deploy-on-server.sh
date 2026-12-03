#!/usr/bin/env bash
# Runs ON THE SERVER, from /opt/erp/<tenant>, started by scripts/deploy.sh (CHW-97).
# Not meant to be run by hand, except to resume: see docs/servers.md.
#
# stdin, one value per line: GHCR pull token, MariaDB root password, Administrator password.
# Settings come from stack.env next to this script (written by deploy.sh, no secret in it).
#
# The work runs detached (setsid + nohup) and logs to deploy.log, so a dropped SSH connection
# does not stop a site creation half-way. This process only follows the log.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log="$dir/deploy.log"

if [[ "${1:-}" != "--worker" ]]; then
	IFS= read -r GHCR_TOKEN
	IFS= read -r DB_ROOT_PASSWORD
	IFS= read -r ADMIN_PASSWORD
	export GHCR_TOKEN DB_ROOT_PASSWORD ADMIN_PASSWORD
	# The worker inherits fd 9 and keeps the lock after this process ends.
	exec 9> "$dir/.deploy.lock"
	flock -n 9 || { echo "another deploy is running: tail -f $log" >&2; exit 1; }
	: > "$log"
	chmod 0600 "$log"
	setsid nohup bash "${BASH_SOURCE[0]}" --worker >> "$log" 2>&1 < /dev/null &
	pid=$!
	exec 9>&-
	tail -n +1 -f --pid="$pid" "$log"
	wait "$pid"
	exit $?
fi

# ---- worker ----
{ true >&9; } 2>/dev/null || { echo "start this script without --worker"; exit 1; }

# shellcheck source=/dev/null
. "$dir/stack.env"
: "${TENANT:?}" "${SITE:?}" "${APPS:?}" "${REGISTRY:?}" "${REGISTRY_USER:?}"
for v in GHCR_TOKEN DB_ROOT_PASSWORD ADMIN_PASSWORD; do
	[[ -n "${!v:-}" ]] || { echo "$v is empty"; exit 1; }
done

dc() { docker compose -f "$dir/compose.yaml" "$@"; }
step() { printf '\n>> %s  [%s]\n' "$*" "$(date -u +%H:%M:%S)"; }

# A deploy recreates the containers a backup or a restore test works in (CHW-95): wait for the
# running one, and hold the backups' lock until the worker ends. Read-only is enough for flock.
if [[ -e /run/erp-backup.lock ]]; then
	exec 7< /run/erp-backup.lock
	if ! flock -n 7; then
		step "wait for the running backup"
		flock -w 3600 7 || { echo "a backup still runs after an hour"; exit 1; }
	fi
fi

# The docs service (stack.<role>.docs_domain) serves this folder; compose does not create a missing
# bind source. scripts/docs-publish.sh fills it; until then a placeholder page answers.
if grep -q '^  docs:' "$dir/compose.yaml"; then
	install -d -m 0755 "$dir/docs"
	[[ -e "$dir/docs/index.html" ]] ||
		printf '<!doctype html><meta charset="utf-8"><title>Guide</title><p>Guide en préparation.</p>\n' \
			> "$dir/docs/index.html"
fi

# The db container reads the root password from this file (compose.mariadb-secrets.yaml).
# The folder is 0700, so only the admin user and root can reach the file on the host.
install -d -m 0700 "$dir/secrets"
secret="$dir/secrets/db_root_password"
if [[ -f "$secret" ]]; then
	# MariaDB keeps the password set on its first start: a new value would not reach it.
	[[ "$(cat "$secret")" == "$DB_ROOT_PASSWORD" ]] ||
		{ echo "db_root_password in sops differs from the one on the server; not changing it"; exit 1; }
else
	step "write the MariaDB root password file"
	(umask 0222 && printf '%s' "$DB_ROOT_PASSWORD" > "$secret.tmp")
	mv "$secret.tmp" "$secret"
fi

step "check compose.yaml"
dc config -q

# A deploy that failed before its end left its images: free the space before pulling a new one.
step "remove unused images"
docker image prune -f | tail -n 1

step "pull images"
trap 'docker logout "$REGISTRY" >/dev/null 2>&1 || true' EXIT
printf '%s' "$GHCR_TOKEN" | docker login "$REGISTRY" -u "$REGISTRY_USER" --password-stdin
# frappe_docker's compose.yaml sets pull_policy: missing, so a plain pull keeps an image already
# here under the same tag: a moving tag (test, prod) would never be updated. Always pull.
dc pull --quiet --policy always
# The token is no longer needed: do not leave it in ~/.docker/config.json.
docker logout "$REGISTRY" >/dev/null
trap - EXIT

step "start the stack"
dc up -d --remove-orphans

step "check the running image"
# The backend must run the image just pulled, not an older one kept under the same tag.
# The image name comes from the backend container itself: the stack runs other images too (traefik).
backend="$(dc ps -q backend)"
img="$(docker inspect "$backend" --format '{{.Config.Image}}')"
want="$(docker image inspect "$img" --format '{{.Id}}')"
have="$(docker inspect "$backend" --format '{{.Image}}')"
[[ "$want" == "$have" ]] || { echo "backend runs $have, not $img ($want)" >&2; exit 1; }
echo "$img ${want:7:12}"

step "wait for the configurator"
for _ in $(seq 1 60); do
	state="$(dc ps -a --format '{{.State}} {{.ExitCode}}' configurator 2>/dev/null || true)"
	case "$state" in
		"exited 0") break ;;
		exited*) echo "configurator failed: $state"; dc logs --tail 50 configurator; exit 1 ;;
	esac
	sleep 5
done
[[ "$state" == "exited 0" ]] || { echo "configurator did not finish: $state"; exit 1; }

bench() { dc exec -T backend bench "$@"; }

if ! dc exec -T backend test -d "sites/$SITE"; then
	step "new-site $SITE"
	# Passwords go through stdin, not the docker command line. The script expands in the container.
	# shellcheck disable=SC2016
	printf '%s\n%s\n' "$DB_ROOT_PASSWORD" "$ADMIN_PASSWORD" | dc exec -T backend bash -c '
		IFS= read -r db_root; IFS= read -r admin
		bench new-site "$0" --mariadb-user-host-login-scope=% \
			--db-root-username root --db-root-password "$db_root" --admin-password "$admin"
	' "$SITE"
	bench --site "$SITE" execute frappe.db.set_single_value --args '["Print Settings", "pdf_generator", "chrome"]'
	bench --site "$SITE" execute frappe.db.commit
fi

# Install in the tenant file order (erpnext, hrms, generic apps, tenant app). Safe to run again.
installed="$(bench --site "$SITE" list-apps --format json 2>/dev/null || true)"
for app in $APPS; do
	if ! grep -q "\"$app\"" <<<"$installed"; then
		step "install-app $app"
		bench --site "$SITE" install-app "$app"
	fi
done

step "migrate $SITE"
bench --site "$SITE" migrate
bench --site "$SITE" enable-scheduler

# The public URL in links, emails and redirects: https://<domain>. Nothing to set without a domain.
if [[ -n "${DOMAIN:-}" ]]; then
	step "host_name https://$DOMAIN"
	bench --site "$SITE" set-config host_name "https://$DOMAIN"
fi

# Each deploy pulls a new image of several GB and leaves the previous one untagged: remove the
# images no container uses, or the disk fills up after a few deploys.
step "remove unused images"
docker image prune -f | tail -n 1

step "done"
bench --site "$SITE" list-apps
dc ps
