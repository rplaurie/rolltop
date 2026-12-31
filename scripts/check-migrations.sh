#!/usr/bin/env bash
# Usage: scripts/check-migrations.sh <version in the live feed, or empty>
#
# Compare with the deployed Worker. A push can include several commits, and the
# last GitHub release may have failed or skipped publication.
set -euo pipefail
cd "$(dirname "$0")/.."

published="${1:-}"
tag="refs/tags/v$published"
if [[ ! "$published" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || ! git show-ref --verify --quiet "$tag"; then
  # First deploy, a manual version without a tag, or an unavailable feed.
  # Let D1's record of applied files decide what's missing.
  echo true
  exit
fi

# D1 records filenames. Changing an applied file wouldn't update the database.
changes="$(git diff --no-renames --name-status "$tag" HEAD -- 'server/migrations/*.sql')"
if [[ -z "$changes" ]]; then
  echo false
elif grep -qv '^A[[:space:]]' <<< "$changes"; then
  echo "error: add a new migration instead of changing or removing one deployed in v$published." >&2
  echo "$changes" >&2
  exit 1
else
  echo true
fi
