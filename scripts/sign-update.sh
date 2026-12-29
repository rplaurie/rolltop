#!/usr/bin/env bash
# Usage: scripts/sign-update.sh <zip> <feed> <release notes> [<options for generate_appcast>]
#
# Writes the feed that offers a zipped app as an update, without changing the zip. Sparkle's own
# tool signs both, with the private key in the login keychain. To use another key, add
# `--ed-key-file <file>`, or `--ed-key-file -` to read it from standard input. The app says
# where the feed is; the zip has to be next to it.
set -euo pipefail

zip="$1"
feed="$2"
notes="$3"
shift 3
root="$(cd "$(dirname "$0")/.." && pwd)"

temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-update.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
unzip -p "$zip" '*.app/Contents/Info.plist' -x '*.app/*.app/*' > "$temp/Info.plist"
setting() { plutil -extract "$1" raw "$temp/Info.plist"; }
feed_url="$(setting SUFeedURL)"
public_key="$(setting SUPublicEDKey)"

name="$(basename "$zip")"
mkdir "$temp/update"
cp "$zip" "$temp/update/$name"
# The update window shows it.
cp "$notes" "$temp/update/${name%.zip}.md"

# Only this version is in the folder, so the feed offers only this one.
"$root/app/.build/artifacts/app/Sparkle/bin/generate_appcast" "$@" \
  --embed-release-notes --download-url-prefix "${feed_url%/*}/" -o "$temp/feed.xml" "$temp/update"

"$root/scripts/check-update.ts" "$public_key" "$(setting CFBundleVersion)" "$zip" "$temp/feed.xml"
mv "$temp/feed.xml" "$feed"
