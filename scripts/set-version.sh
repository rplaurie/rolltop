#!/usr/bin/env bash
# Usage: scripts/set-version.sh <version>, for example 0.2.0
#
# Changes the app's version everywhere it is written down: core/Cargo.toml, what the crates
# in there ask of each other, and both lock files. Commit the result, unless this is the
# release workflow, which changes only its own copy.
set -euo pipefail

version="${1:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: give a version of three numbers, such as 1.2.3." >&2
  exit 1
fi
old="$(scripts/app-version.sh)"
if [[ "$old" == "$version" || "$(printf '%s\n' "$old" "$version" | sort -V | tail -n 1)" != "$version" ]]; then
  echo "error: the version is $old, and it can only go up." >&2
  exit 1
fi

sed -i '' "s/^version = \"$old\"/version = \"$version\"/" core/Cargo.toml
sed -i '' "/^rolltop-/s/version = \"$old\"/version = \"$version\"/" core/Cargo.toml core/*/Cargo.toml
cargo update --quiet --workspace --manifest-path core/Cargo.toml
cargo update --quiet --workspace --manifest-path server/Cargo.toml
echo "Changed the version from $old to $version."
