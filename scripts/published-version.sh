#!/usr/bin/env bash
# Usage: scripts/published-version.sh <address of the update feed> [<file to save the feed in>]
#
# Prints the version that the published feed offers. Prints nothing if the server says that
# there is no feed yet. Fails if it can't find out, with status 3 if it couldn't read the feed:
# there may well be a published version then.
set -euo pipefail

feed_url="$1"
. "$(dirname "$0")/versions.sh"

temp="$(mktemp "${TMPDIR:-/tmp}/rolltop-feed.XXXXXX")"
trap 'rm -f "$temp"' EXIT
feed="${2:-$temp}"
# 000 if there was no answer, or only a part of it.
status="$(curl -sSL --retry 3 --max-time 30 -o "$feed" -w '%{http_code}' "$feed_url")" || status=000
case "$status" in
  200) ;;
  404)
    echo "There is no published version yet." >&2
    exit
    ;;
  *)
    echo "error: couldn't read $feed_url (status $status), so the published version isn't known." >&2
    exit 3
    ;;
esac

published="$(sed -nE 's/.*<sparkle:version>([0-9]+\.[0-9]+\.[0-9]+)<.*/\1/p' "$feed" | highest_version)"
if [[ -z "$published" ]]; then
  echo "error: $feed_url names no version." >&2
  exit 1
fi
echo "$published"
