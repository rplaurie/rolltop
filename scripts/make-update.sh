#!/usr/bin/env bash
# Usage: scripts/make-update.sh <app> <zip> <feed> [<options for generate_appcast>]
#
# Zips an app and writes the feed that offers the zip as an update. The options are those of
# scripts/sign-update.sh, which signs both. If that fails, neither is written.
set -euo pipefail

app="$1"
zip="$2"
feed="$3"
shift 3
root="$(cd "$(dirname "$0")/.." && pwd)"

temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-update.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
new="$temp/$(basename "$zip")"
ditto -c -k --sequesterRsrc --keepParent "$app" "$new"
"$root/scripts/sign-update.sh" "$new" "$feed" "$root/app/Resources/release-notes.md" "$@"
mv "$new" "$zip"
