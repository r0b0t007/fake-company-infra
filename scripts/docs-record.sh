#!/usr/bin/env bash
# Record a tenant guide's screenshots and videos on a demo site (CHW-113).
# Usage: scripts/docs-record.sh <tenant> <base_url> [flow-slug,...]
#   e.g. scripts/docs-record.sh marone http://docs.localhost:8000
#        scripts/docs-record.sh marone http://docs.localhost:8000 article-creer,devis-commande
#
# Plays each flow of docs-sites/<tenant>/flows with tools/record.cjs, as the demo users listed in
# site.yml (demo_users), and writes docs-sites/<tenant>/media. Use a demo site with made-up data
# only: what it shows ends up on the public guide.
#
# The demo users' password is read from the DEMO_PASSWORD environment variable, or for the local
# demo site docs.localhost from dev/compose.yml (DOCS_DEMO_PASSWORD). It is never printed.
#
# Environment: PWCORE (playwright-core folder), CHROME (Chromium), FFMPEG (default: ffmpeg),
# PYTHON (default: python3, else python).
set -euo pipefail

tenant="${1:?usage: $0 <tenant> <base_url> [flows]}"
base_url="${2:?usage: $0 <tenant> <base_url> [flows]}"
only="${3:-}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
site_dir="$here/docs-sites/$tenant"
PYTHON="${PYTHON:-$(command -v python3 || command -v python)}"
FFMPEG="${FFMPEG:-$(command -v ffmpeg || true)}"
[[ -f "$site_dir/site.yml" ]] || { echo "no guide for $tenant" >&2; exit 1; }
[[ -n "${PWCORE:-}" && -d "$PWCORE" ]] || { echo "set PWCORE to a playwright-core folder" >&2; exit 1; }
[[ -n "${CHROME:-}" && -x "$CHROME" ]] || { echo "set CHROME to a Chromium executable" >&2; exit 1; }
[[ -n "$FFMPEG" ]] || { echo "ffmpeg is required" >&2; exit 1; }

if [[ -z "${DEMO_PASSWORD:-}" && "$base_url" =~ ^http://docs\.localhost(:[0-9]+)?$ ]]; then
	DEMO_PASSWORD="$(sed -n 's/^ *DOCS_DEMO_PASSWORD: *//p' "$here/dev/compose.yml" | head -1)"
fi
[[ -n "${DEMO_PASSWORD:-}" ]] || { echo "set DEMO_PASSWORD (demo users' password)" >&2; exit 1; }
export DEMO_PASSWORD

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
"$PYTHON" "$here/docs-sites/tools/flows_json.py" "$site_dir" > "$work/flows.json"
mkdir -p "$site_dir/media"

to_native() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
FLOWS_JSON="$(to_native "$work/flows.json")" MEDIA_DIR="$(to_native "$site_dir/media")" \
	BASE_URL="$base_url" ONLY="$only" FFMPEG="$FFMPEG" \
	node "$(to_native "$here/docs-sites/tools/record.cjs")"
