#!/usr/bin/env bash
# Builds the app and zips it into build/Rolltop-<version>.zip, where
# scripts/build-site.sh picks it up for the download page.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

# The page says "Apple silicon", and bundle-app.sh builds for this Mac's processor.
if [[ "$(uname -m)" != arm64 ]]; then
  echo "Run this on a Mac with Apple silicon. This one is $(uname -m)." >&2
  exit 1
fi

scripts/bundle-app.sh

zip="build/Rolltop-$(scripts/app-version.sh).zip"
rm -f build/Rolltop-*.zip
ditto -c -k --keepParent build/Rolltop.app "$zip"

echo "Packaged $root/$zip"
