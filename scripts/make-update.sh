#!/usr/bin/env bash
# Usage: scripts/make-update.sh <app> <zip> <feed> [<options for generate_appcast>]
#
# Zips an app and writes the feed that offers the zip as an update. Sparkle's own tool signs
# both, with the private key in the login keychain. For a test key in a file, add
# `--ed-key-file <file>`. The app says where the feed is; the zip has to be next to it.
set -euo pipefail

app="$1"
zip="$2"
feed="$3"
shift 3
root="$(cd "$(dirname "$0")/.." && pwd)"

setting() { plutil -extract "$1" raw "$app/Contents/Info.plist"; }
feed_url="$(setting SUFeedURL)"
public_key="$(setting SUPublicEDKey)"

temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-update.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
name="$(basename "$zip")"
mkdir "$temp/update"
ditto -c -k --sequesterRsrc --keepParent "$app" "$temp/update/$name"
# The update window shows it.
cp "$root/app/Resources/release-notes.md" "$temp/update/${name%.zip}.md"

# Only this version is in the folder, so the feed offers only this one.
"$root/app/.build/artifacts/app/Sparkle/bin/generate_appcast" "$@" \
  --embed-release-notes --download-url-prefix "${feed_url%/*}/" -o "$temp/feed.xml" "$temp/update"

"$root/scripts/check-update.ts" "$public_key" "$(setting CFBundleVersion)" "$temp/update/$name" "$temp/feed.xml"
mv "$temp/update/$name" "$zip"
mv "$temp/feed.xml" "$feed"
