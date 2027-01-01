#!/usr/bin/env bash
# Usage: scripts/check-version.sh <version> <address of the update feed> [<zip>]
#
# Prints the published version, if there is one, so CI can compare migrations with that release.
# Fails unless the version is higher than the one in the published feed. Nobody who has
# that one would get the update otherwise. Also fails if the feed can't be read, with status 3.
#
# With a zip, the version may also be the published one if the feed offers this same zip. So the
# release workflow can finish what an earlier run didn't, but never replaces another build.
#
# To package the published version again anyway, use:
# ROLLTOP_SAME_VERSION=1 scripts/package-app.sh --notarize rolltop
set -euo pipefail

version="$1"
feed_url="$2"
zip="${3:-}"
scripts="$(dirname "$0")"
. "$scripts/versions.sh"

feed="$(mktemp "${TMPDIR:-/tmp}/rolltop-feed.XXXXXX")"
trap 'rm -f "$feed"' EXIT
published="$("$scripts/published-version.sh" "$feed_url" "$feed")"
[[ -n "$published" ]] || exit 0

if [[ -n "$zip" ]] && ! is_higher "$version" "$published"; then
  # The feed has the zip's length and signature.
  if [[ "$version" != "$published" ]]; then
    echo "error: this is version $version, but $published is published already." >&2
  elif "$scripts/check-update.ts" "$("$scripts/update-key.sh")" "$version" "$zip" "$feed"; then
    echo "$version is published already, with this same zip." >&2
    echo "$published"
    exit
  else
    echo "error: $version is published already, and couldn't be confirmed to be this build. It stays as it is." >&2
  fi
  echo "The next push to main gets a higher version than the published one." >&2
  exit 1
fi

if [[ "$version" == "$published" && "${ROLLTOP_SAME_VERSION:-}" == 1 ]]; then
  echo "warning: $version is published already. Whoever has it won't get this build." >&2
elif ! is_higher "$version" "$published"; then
  echo "error: this is version $version, but $published is published already." >&2
  echo "To release an update, which raises the version, use: bun run publish" >&2
  echo "To package the published version again, use: ROLLTOP_SAME_VERSION=1 scripts/package-app.sh --notarize rolltop" >&2
  echo "To deploy the Worker with the app that was last packaged, use: bun run deploy" >&2
  exit 1
fi
echo "$published"
