#!/usr/bin/env bash
# Usage: scripts/check-version.sh <version> <address of the update feed>
#
# Fails unless the version is higher than the one in the published feed. Nobody who has
# that one would get the update otherwise. To package the published version again anyway,
# for example because its zip is gone, set ROLLTOP_SAME_VERSION=1.
set -euo pipefail

version="$1"
feed_url="$2"

feed="$(mktemp "${TMPDIR:-/tmp}/rolltop-feed.XXXXXX")"
trap 'rm -f "$feed"' EXIT
# 000 if there was no answer.
status="$(curl -sSL --max-time 30 -o "$feed" -w '%{http_code}' "$feed_url" || true)"
case "$status" in
  200) ;;
  404)
    echo "There is no published version yet."
    exit
    ;;
  *)
    echo "warning: couldn't read $feed_url (status $status), so nothing checked that $version is newer than the published version." >&2
    exit
    ;;
esac

published="$(sed -n 's/.*<sparkle:version>\([0-9.]*\)<.*/\1/p' "$feed" | sort -V | tail -n 1)"
if [[ -z "$published" ]]; then
  echo "error: $feed_url names no version." >&2
  exit 1
fi
if [[ "$version" == "$published" && "${ROLLTOP_SAME_VERSION:-}" == 1 ]]; then
  echo "warning: $version is published already. Whoever has it won't get this build." >&2
elif [[ "$version" == "$published" || "$(printf '%s\n' "$version" "$published" | sort -V | tail -n 1)" != "$version" ]]; then
  echo "error: this is version $version, but $published is published already." >&2
  echo "To release an update, raise the version with scripts/set-version.sh." >&2
  echo "To deploy the Worker with the app that was last packaged, use: bun run deploy" >&2
  exit 1
fi
