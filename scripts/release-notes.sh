#!/usr/bin/env bash
# Usage: scripts/release-notes.sh <version>
#
# Prints what is new in this version, the current commit, as Markdown: the commits since the
# release before it, and then app/Resources/release-notes.md. GitHub and the update window
# show it.
set -euo pipefail

version="$1"
cd "$(dirname "$0")/.."

previous="$(git tag --merged HEAD | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | grep -vxF "v$version" | sort -V | tail -n 1 || true)"
if [[ -n "$previous" ]]; then
  # Leaves out the "Release 1.2.3" commits of scripts/publish.sh. They only raise the version,
  # and not always to this one. Shows the other titles as they were written. The invisible
  # character after @ keeps GitHub from telling someone with that name.
  git log --no-merges --reverse --format=%s "$previous..HEAD" |
    perl -CSD -ne 'next if /^Release \d+\.\d+\.\d+$/; s/([\\`*_\[\]<>&~|#])/\\$1/g; s/@/@\x{200B}/g; print "- $_"'
else
  echo "The first release."
fi

notes=app/Resources/release-notes.md
if [[ -s "$notes" ]]; then
  echo
  cat "$notes"
fi
