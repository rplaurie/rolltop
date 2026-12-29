#!/usr/bin/env bash
# Usage: scripts/published-version.sh <address of the update feed>
#
# Prints the version that the published feed offers. Prints nothing if there is no feed yet,
# and also, with a warning, if it can't be read.
set -euo pipefail

feed_url="$1"
. "$(dirname "$0")/versions.sh"

feed="$(mktemp "${TMPDIR:-/tmp}/rolltop-feed.XXXXXX")"
trap 'rm -f "$feed"' EXIT
# 000 if there was no answer.
status="$(curl -sSL --max-time 30 -o "$feed" -w '%{http_code}' "$feed_url" || true)"
case "$status" in
  200) ;;
  404)
    echo "There is no published version yet." >&2
    exit
    ;;
  *)
    echo "warning: couldn't read $feed_url (status $status), so nothing checks that the new version is higher than the published one." >&2
    exit
    ;;
esac

published="$(sed -n 's/.*<sparkle:version>\([0-9.]*\)<.*/\1/p' "$feed" | highest_version)"
if [[ -z "$published" ]]; then
  echo "error: $feed_url names no version." >&2
  exit 1
fi
echo "$published"
