#!/usr/bin/env bash
# Prints the app's version, from core/Cargo.toml. It is also the build number, by which
# installed apps decide whether an update is newer than they are: so three numbers, and
# never lower than the one before. scripts/check-version.sh compares it to the published one.
# On main it is only the lowest version for the next release: scripts/release-version.sh.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$root/core/Cargo.toml" | head -n 1)"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: \`version\` in core/Cargo.toml is \"$version\". It has to be three numbers, such as 1.2.3." >&2
  exit 1
fi
echo "$version"
