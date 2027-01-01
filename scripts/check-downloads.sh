#!/usr/bin/env bash
# Usage: scripts/check-downloads.sh <version> <folder>
#
# Fails unless Apple has accepted the disk image and the zip in the folder, and they have our
# signature. A Mac always finds that out itself, with scripts/verify-downloads.sh. Linux can't:
# there, ROLLTOP_VERIFIED must be the line that scripts/hash-files.sh printed on the Mac that
# verified these same files, for this commit and version.
set -euo pipefail

version="$1"
folder="$2"
scripts="$(dirname "$0")"

if [[ "$(uname -s)" == Darwin ]]; then
  exec "$scripts/verify-downloads.sh" "$version" "$folder"
fi
if [[ -z "${ROLLTOP_VERIFIED:-}" ]]; then
  echo "error: only a Mac can verify the downloads, and none has verified these." >&2
  exit 1
fi
exec "$scripts/hash-files.sh" --check "$ROLLTOP_VERIFIED" "$version" "$folder" "Rolltop-$version.dmg" "Rolltop-$version.zip"
