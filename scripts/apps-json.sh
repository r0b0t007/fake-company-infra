#!/usr/bin/env bash
# Print the apps.json for a tenant image build to stdout (CHW-93).
# Usage: APPS_READ_TOKEN=... scripts/apps-json.sh tenants/<tenant>.yml > "$RUNNER_TEMP/apps.json"
#
# Private apps get the token in their clone URL, so the output is a secret: write it only to a
# temporary file outside the repo, pass it as the BuildKit secret apps_json, delete it after.
set -euo pipefail

tenant_file="${1:?usage: $0 tenants/<tenant>.yml}"

for tool in yq jq; do
	command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done
[[ -f "$tenant_file" ]] || { echo "tenant file not found: $tenant_file" >&2; exit 1; }

apps="$(yq -o=json '.apps // []' "$tenant_file")"
[[ "$(jq 'length' <<<"$apps")" -gt 0 ]] || { echo "no apps: in $tenant_file" >&2; exit 1; }

# Reject anything that is not a plain GitHub HTTPS URL and a plain branch name.
bad="$(jq -r '.[] | select(
		((.url // "") | test("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$") | not)
		or ((.branch // "") | test("^[A-Za-z0-9._/-]+$") | not)
	) | "\(.url) \(.branch)"' <<<"$apps")"
[[ -z "$bad" ]] || { echo "bad app entry: $bad" >&2; exit 1; }

if jq -e 'any(.[]; .private == true)' <<<"$apps" >/dev/null; then
	[[ -n "${APPS_READ_TOKEN:-}" ]] || { echo "APPS_READ_TOKEN is not set and some apps are private" >&2; exit 1; }
fi

# The token is read from the environment ($ENV), never passed on a command line.
jq '[.[] | {
	url: (if .private == true
		then (.url | sub("^https://"; "https://x-access-token:\($ENV.APPS_READ_TOKEN)@"))
		else .url end),
	branch: .branch
}]' <<<"$apps"
