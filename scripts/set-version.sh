#!/usr/bin/env bash
# Usage: scripts/set-version.sh <version>, for example 0.2.0
#
# Changes the app's version everywhere it is written down: core/Cargo.toml, from which all
# crates in core/ take it, and both lock files. scripts/publish.sh runs this, and commits those
# three files or puts them back. The release workflow changes only its own copy.
set -euo pipefail

version="${1:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
. scripts/versions.sh

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: give a version of three numbers, such as 1.2.3." >&2
  exit 1
fi
old="$(scripts/app-version.sh)"
if ! is_higher "$version" "$old"; then
  echo "error: the version is $old, and it can only go up." >&2
  exit 1
fi

# Perl, because `sed -i` takes other arguments on macOS than on Linux.
old="$old" version="$version" perl -pi -e 's/^version = "\Q$ENV{old}\E"/version = "$ENV{version}"/' core/Cargo.toml

# In the lock files, only the version of those crates. Cargo would do this too, but it needs
# its index of crates.io for that: from the network, or already on this Mac. Crates from
# elsewhere have a `source` after their version.
crates="$(grep -l '^version\.workspace = true' core/*/Cargo.toml | xargs sed -n 's/^name = "\(.*\)"/\1/p')"
crates="$crates" version="$version" perl -0pi -e '
  BEGIN { $names = join "|", map quotemeta, split " ", $ENV{crates} }
  s/^(name = "(?:$names)"\nversion = )"[^"\n]*"\n(?!source)/$1"$ENV{version}"\n/mg
' core/Cargo.lock server/Cargo.lock
echo "Changed the version from $old to $version."
