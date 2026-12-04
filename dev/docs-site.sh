#!/usr/bin/env bash
# Local demo site docs.localhost, to record the user guide (CHW-113). Run from fake-company-infra/
# with the dev stack up (./dev/up.sh):
#   ./dev/docs-site.sh [tenant]          (default tenant: marone)
#
# Creates docs.localhost with ERPNext and the tenant's apps (from the tenant file, so the same
# roles, role matrix and branding as the tenant), completes the setup wizard with a made-up
# company, migrates, then loads docs-sites/<tenant>/demo/seed.py: demo users (one per role),
# items, customer, supplier and one full chain of documents, all fictional ("Exemple").
# Safe to run again. The demo users' password is DOCS_DEMO_PASSWORD in dev/compose.yml (a local
# test value); it is passed to the container, never printed.
set -euo pipefail

tenant="${1:-marone}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
site=docs.localhost
seed="$here/docs-sites/$tenant/demo/seed.py"
[[ -f "$seed" ]] || { echo "no demo seed for $tenant: $seed" >&2; exit 1; }
command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
apps="$(yq -r '[.apps[].url | sub(".*/"; "")] | join(" ")' "$here/tenants/$tenant.yml")"
password="$(sed -n 's/^ *DOCS_DEMO_PASSWORD: *//p' "$here/dev/compose.yml" | head -1)"
[[ -n "$password" ]] || { echo "DOCS_DEMO_PASSWORD missing in dev/compose.yml" >&2; exit 1; }

compose_file="$here/dev/compose.yml"
# Git Bash: the container paths below must not be rewritten, so give docker a Windows path here.
command -v cygpath >/dev/null && compose_file="$(cygpath -m "$compose_file")"
dc() { MSYS_NO_PATHCONV=1 docker compose -f "$compose_file" exec -T "$@"; }
bench() { dc -w /home/frappe/benches/frappe-bench frappe bench "$@"; }

if ! dc frappe test -d "/home/frappe/benches/frappe-bench/sites/$site"; then
	echo ">> new-site $site"
	dc -w /home/frappe/benches/frappe-bench frappe bash -c "bench new-site $site \
		--db-root-username root --db-root-password \"\$DB_ROOT_PASSWORD\" \
		--admin-password \"\$ADMIN_PASSWORD\" --mariadb-user-host-login-scope='%'"
	bench --site "$site" execute frappe.db.set_single_value --args '["Print Settings", "pdf_generator", "chrome"]'
fi
for app in $apps; do
	[[ "$app" == frappe ]] && continue
	if ! bench --site "$site" list-apps | grep -q "^$app"; then
		echo ">> install $app"
		bench --site "$site" install-app "$app"
	fi
done

echo ">> setup wizard"
# Made-up company; the bank account makes the company's own Bank account (the cheque account
# waits for one). frappe's setup_complete runs the apps' setup stages and marks setup done.
year="$(date +%Y)"
bench --site "$site" execute frappe.desk.page.setup_wizard.setup_wizard.setup_complete --kwargs "{
	\"args\": {\"language\": \"fr\", \"country\": \"Morocco\", \"timezone\": \"Africa/Casablanca\",
	\"currency\": \"MAD\", \"company_name\": \"Marone Professional (démo)\", \"company_abbr\": \"MP\",
	\"chart_of_accounts\": \"Standard\", \"fy_start_date\": \"$year-01-01\", \"fy_end_date\": \"$year-12-31\",
	\"bank_account\": \"Banque Exemple\", \"setup_demo\": 0}}" | tail -3

echo ">> migrate (fixtures, role matrix, branding)"
bench --site "$site" migrate >/dev/null
echo ">> demo data"
dc -w /home/frappe/benches/frappe-bench/sites -e DOCS_SITE="$site" -e DOCS_DEMO_PASSWORD="$password" \
	frappe ../env/bin/python - < "$seed"
bench --site "$site" clear-cache
echo ">> done: http://$site:8000 (demo users demo.<role>@example.com)"
