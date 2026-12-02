#!/usr/bin/env bash
# Runs ON THE SERVER as root, from erp-backup.timer at 01:00, 07:00, 13:00 and 19:00 UTC (CHW-95).
# Installed by scripts/backup-install.sh. Settings in /etc/erp-backup/backup.env (no secret); the
# restic password and the rclone login sit next to it, readable by root only.
#
# Each run: `bench backup` of the database and site config into one fixed folder of the sites
# volume, then restic sends it, encrypted, to the repository (a Google Drive folder through
# rclone). The full run, at FULL_HOUR, also sends the site's public/files and private/files
# folders as they are (restic sends only new or changed files; no tar copy on disk). A full run
# missed for FULL_CATCH_UP_HOURS is done by the next run. The full run then forgets old
# snapshots; on Sundays it also prunes the repository and reads back a part of its data.
# The monitor (erp-monitor) alerts on a failed run, a failed retention or check, or a last good
# run that is too old.
#
# Backups and deploys wait for each other: both hold /run/erp-backup.lock while they work.
#
#   erp-backup                 the timer's run: full at FULL_HOUR (or to catch up), else database
#   erp-backup --full          a full backup now
#   erp-backup --init          create the repository if it does not exist yet
#   erp-backup --snapshots     list the snapshots of this server
#   erp-backup --restore-test  restore the latest full backup into a scratch site, compare, drop it
#   erp-backup --restic ARGS   any restic command on this server's repository (restores by hand)
#
# ERP_BACKUP_CONF and ERP_BACKUP_STATE move the settings and the state folder (tests).
# The bash -c scripts given to the backend container expand there, from their arguments.
# shellcheck disable=SC2016
set -Eeuo pipefail # -E: the ERR traps below fire inside functions too

conf="${ERP_BACKUP_CONF:-/etc/erp-backup/backup.env}"
# shellcheck source=/dev/null
. "$conf"
: "${TENANT:?}" "${ROLE:?}" "${SITE:?}" "${RESTIC_REPOSITORY:?}"
export RESTIC_REPOSITORY
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-/etc/erp-backup/restic-password}"
export RCLONE_CONFIG="${RCLONE_CONFIG:-/etc/erp-backup/rclone.conf}"
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/var/cache/erp-backup}"
FULL_HOUR="${FULL_HOUR:-01}"                       # UTC hour of the daily full backup
FULL_CATCH_UP_HOURS="${FULL_CATCH_UP_HOURS:-25}"  # a run after this many hours without one is full
CHECK_SUBSET="${CHECK_SUBSET:-10%}"                # share of the data read back on Sundays

state="${ERP_BACKUP_STATE:-/var/lib/erp-backup}"
stack_dir="/opt/erp/$TENANT"
backup_host="$TENANT-$ROLE"   # restic --host: one repository may hold several servers
bench_sites=/home/frappe/frappe-bench/sites
# Relative to the sites folder. Not in private/backups: Frappe clears that folder and fails on a
# subfolder. Not in private/files either, so they are never part of the backed-up files.
out_rel="$SITE/private/erp-backup"
restore_rel="$SITE/private/erp-restore-test"
install -d -m 0700 "$state" "$RESTIC_CACHE_DIR"

dc() { docker compose -f "$stack_dir/compose.yaml" "$@"; }
bench() { dc exec -T backend bench "$@"; }
log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# Path of the sites volume on the host, read from the backend container.
sites_dir() {
	local id dir
	id="$(dc ps -q backend)"
	[[ -n "$id" ]] || { echo "the backend container is not running" >&2; return 1; }
	dir="$(docker inspect "$id" --format \
		"{{range .Mounts}}{{if eq .Destination \"$bench_sites\"}}{{.Source}}{{end}}{{end}}")"
	[[ -d "$dir" ]] || { echo "sites volume not found" >&2; return 1; }
	printf '%s' "$dir"
}

# The monitor reads these files: last-db and last-full (time of the last good backup); error
# (why the last backup failed, removed by the next good one); check-error (why the last
# retention or check failed, removed only by the next good retention: a damaged repository
# stays reported).
failed() { printf '%s, %s\n' "$(date -u '+%Y-%m-%d %H:%M UTC')" "$2" > "$state/$1"; }

# Hours since the last good full backup; a large number when there is none.
full_age() {
	local t
	# date -d "" is today's midnight, not an error: test the file first.
	t="$(cat "$state/last-full" 2>/dev/null)" && [[ -n "$t" ]] && t="$(date -d "$t" +%s 2>/dev/null)" || t=0
	echo $((($(date +%s) - t) / 3600))
}

backup() { # db | full
	local kind="$1" sites out
	sites="$(sites_dir)"
	out="$sites/$out_rel"
	log "bench backup (database)"
	# The folder is emptied each time: it holds one backup, the one sent to the repository.
	dc exec -T backend bash -c 'rm -rf "$0" && mkdir -p "$0"' "$bench_sites/$out_rel"
	bench --site "$SITE" backup --backup-path "$bench_sites/$out_rel"
	# restic cannot deduplicate a compressed dump from one run to the next; it compresses itself.
	gunzip "$out"/*-database.sql.gz
	ls "$out"/*-database.sql >/dev/null
	local paths=("$out")
	if [[ "$kind" == full ]]; then
		paths+=("$sites/$SITE/public/files" "$sites/$SITE/private/files")
	fi
	log "restic backup ($kind)"
	# The same paths each time, so the retention groups the snapshots of this server and kind.
	restic backup --quiet --host "$backup_host" --tag "$kind" "${paths[@]}"
	date -u '+%Y-%m-%d %H:%M UTC' > "$state/last-db"
	[[ "$kind" == full ]] && cp "$state/last-db" "$state/last-full"
	log "done: database $(du -sh "$out" | cut -f1)$([[ "$kind" == full ]] && echo ", files $(du -sch "${paths[@]:1}" | tail -1 | cut -f1)")"
}

retention() {
	log "retention"
	# Locks left by a run that was killed (reboot, timeout) would block forget and prune for ever.
	restic unlock --quiet
	# Database-only snapshots: the last two days. Full ones: 7 days, 4 weeks, 12 months, and the
	# last one of each year for 10 years.
	restic forget --quiet --host "$backup_host" --tag db --group-by host,tags --keep-last 8
	restic forget --quiet --host "$backup_host" --tag full --group-by host,tags \
		--keep-daily 7 --keep-weekly 4 --keep-monthly 12 --keep-yearly 10
	# Pruning rewrites pack files on Drive: once a week is enough. Deleted packs go to the Drive
	# trash (30 days).
	if [[ "$(date -u +%u)" == 7 ]]; then
		log "prune, then check reading back $CHECK_SUBSET of the data"
		restic prune --quiet
		restic check --quiet --read-data-subset "$CHECK_SUBSET"
	fi
	rm -f "$state/check-error"
}

init() {
	if restic cat config >/dev/null 2>&1; then
		log "repository already there: $RESTIC_REPOSITORY"
	else
		restic init
	fi
}

# Restore the latest full backup into a scratch site, compare a few counts with the live site,
# check every attachment is back on disk, then drop the scratch site. Its scheduler is paused
# and its emails muted from the start.
check_site="restore-check.local"
db_root=""
restore_cleanup() {
	if dc exec -T backend test -d "$bench_sites/$check_site"; then
		printf '%s\n' "$db_root" | dc exec -T backend bash -c '
			IFS= read -r db_root
			# Archived outside the bench, then removed: the copy holds the files and the live key.
			bench drop-site "$0" --db-root-username root --db-root-password "$db_root" --no-backup \
				--force --archived-sites-path /tmp/erp-restore-archive
			rm -rf /tmp/erp-restore-archive
		' "$check_site" || echo "WARNING: $check_site could not be dropped: drop it by hand" >&2
	fi
	local sites
	sites="$(sites_dir)" && rm -rf "${sites:?}/$restore_rel"
}

restore_test() {
	local sites tmp snap
	sites="$(sites_dir)"
	tmp="$sites/$restore_rel"
	db_root="$(cat "$stack_dir/secrets/db_root_password")"
	trap restore_cleanup EXIT
	restore_cleanup

	# One snapshot ID for the three restores, so they come from the same backup.
	snap="$(restic snapshots latest --host "$backup_host" --tag full --json |
		python3 -c 'import json, sys; print(json.load(sys.stdin)[0]["short_id"])')"
	log "restic restore of the full snapshot $snap"
	restic snapshots "$snap" --compact | sed -n 3p
	restic restore "$snap:$sites/$out_rel" --target "$tmp/backup"
	restic restore "$snap:$sites/$SITE/public/files" --target "$tmp/public-files"
	restic restore "$snap:$sites/$SITE/private/files" --target "$tmp/private-files"
	# restic makes the target folders root-only; the container's user must read them.
	chown -R --reference="$sites/$SITE/private/files" "$tmp"

	# Frappe creates encryption_key the first time it encrypts a password: a site without one has
	# nothing to read back. One that has it must find it in its backup.
	if grep -q '"encryption_key"' "$sites/$SITE/site_config.json" &&
		! grep -q '"encryption_key"' "$tmp"/backup/*-site_config_backup.json; then
		echo "the backup has no encryption_key: saved passwords could not be read back" >&2
		return 1
	fi

	log "new site $check_site and restore"
	printf '%s\n' "$db_root" | dc exec -T backend bash -c '
		set -euo pipefail
		IFS= read -r db_root
		site="$0" dir="$1" site_dir="$2"
		sql="$(ls "$dir"/backup/*-database.sql)"
		bench new-site "$site" --mariadb-user-host-login-scope=% --db-root-username root \
			--db-root-password "$db_root" --admin-password "$(head -c 24 /dev/urandom | base64)" >/dev/null
		bench --site "$site" set-config -p pause_scheduler 1
		bench --site "$site" set-config -p mute_emails 1
		# The original key, if the site has one, so saved passwords read as after a real restore.
		key="$(python3 -c "import json, sys; print(json.load(open(sys.argv[1])).get(\"encryption_key\", \"\"))" "$dir"/backup/*-site_config_backup.json)"
		[[ -z "$key" ]] || bench --site "$site" set-config encryption_key "$key"
		bench --site "$site" restore "$sql" --db-root-username root --db-root-password "$db_root" --force
		# Again after the restore, in case it rewrote the site config.
		bench --site "$site" set-config -p pause_scheduler 1
		bench --site "$site" set-config -p mute_emails 1
		# The attachments, moved (same volume: no copy) into the scratch site.
		find "$dir/public-files" -mindepth 1 -maxdepth 1 -exec mv -t "$site_dir/public/files" {} +
		find "$dir/private-files" -mindepth 1 -maxdepth 1 -exec mv -t "$site_dir/private/files" {} +
	' "$check_site" "$bench_sites/$restore_rel" "$bench_sites/$check_site"

	log "compare with the live site (counts differ: the live site kept working since the backup)"
	local dt live restored bad=0
	printf '%-18s %8s %8s\n' DocType live restauré
	for dt in User Customer Supplier Item "Sales Invoice" "Purchase Invoice" "Journal Entry" "Stock Ledger Entry" File; do
		# bench execute prints nothing for a result of 0.
		live="$(bench --site "$SITE" execute frappe.db.count --args "[\"$dt\"]" | tail -1)"
		restored="$(bench --site "$check_site" execute frappe.db.count --args "[\"$dt\"]" | tail -1)"
		live="${live:-0}" restored="${restored:-0}"
		printf '%-18s %8s %8s\n' "$dt" "$live" "$restored"
		[[ "$restored" =~ ^[0-9]+$ && "$live" =~ ^[0-9]+$ ]] || { bad=1; continue; }
		# Nothing restored where the live site has data: a wrong or empty backup.
		if ((live > 0 && restored == 0)); then bad=1; fi
	done

	# Every attachment record (File, not a folder) of the restored site must have its file on disk.
	local files
	files="$(dc exec -T backend bash -c '
		bench --site "$0" execute frappe.get_all \
			--kwargs "{\"doctype\": \"File\", \"filters\": {\"is_folder\": 0}, \"pluck\": \"file_url\", \"limit_page_length\": 0}" |
			tail -1 > /tmp/erp-restore-file-urls.json
		python3 - "$1" /tmp/erp-restore-file-urls.json <<"EOF"
import json, os, sys
site = sys.argv[1]
text = open(sys.argv[2]).read().strip()
urls = json.loads(text) if text.startswith("[") else []
local = [u for u in urls if u and u.startswith(("/files/", "/private/files/"))]
missing = [u for u in local if not os.path.isfile(site + ("/public" if u.startswith("/files/") else "") + u)]
print(len(local), len(missing))
for u in missing[:10]:
	print("missing:", u, file=sys.stderr)
EOF
		rm -f /tmp/erp-restore-file-urls.json
	' "$check_site" "$bench_sites/$check_site")"
	local on_record missing
	read -r on_record missing <<<"$files"
	echo "attachments: $on_record in the restored site, $missing missing on disk"
	[[ "$missing" == 0 ]] || bad=1
	((bad == 0)) || { echo "the restored site does not match the live one" >&2; return 1; }
	log "restore test passed"
}

# One run at a time, and never during a deploy: deploy-on-server.sh holds this lock too.
exec 8> /run/erp-backup.lock
flock -w 3600 8 || { echo "a backup or a deploy still holds /run/erp-backup.lock after an hour" >&2; exit 1; }

case "${1:-}" in
"")
	kind=db
	if [[ "$(date -u +%H)" == "$FULL_HOUR" ]] || (($(full_age) >= FULL_CATCH_UP_HOURS)); then kind=full; fi
	trap 'failed error "sauvegarde ($kind) en échec"' ERR
	backup "$kind"
	rm -f "$state/error"
	if [[ "$kind" == full ]]; then
		trap 'failed check-error "rétention ou contrôle du dépôt en échec"' ERR
		retention
	fi
	;;
--full)
	trap 'failed error "sauvegarde (full) en échec"' ERR
	backup full
	rm -f "$state/error"
	;;
--init) init ;;
--snapshots) restic snapshots --host "$backup_host" ;;
--restore-test) restore_test ;;
--restic)
	shift
	restic "$@"
	;;
*)
	echo "usage: erp-backup [--full | --init | --snapshots | --restore-test | --restic ARGS]" >&2
	exit 2
	;;
esac
