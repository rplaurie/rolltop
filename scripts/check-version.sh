#!/usr/bin/env bash
# Usage: scripts/check-version.sh <version> <address of the update feed>
#
# Prints the published version, if known, so CI can compare migrations with that release.
# Fails unless the version is higher than the one in the published feed. Nobody who has
# that one would get the update otherwise. To package the published version again anyway,
# use: ROLLTOP_SAME_VERSION=1 scripts/package-app.sh --notarize rolltop
set -euo pipefail

version="$1"
feed_url="$2"
. "$(dirname "$0")/versions.sh"

published="$("$(dirname "$0")/published-version.sh" "$feed_url")"
[[ -n "$published" ]] || exit 0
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
