#!/usr/bin/env bash
# Usage: scripts/release-version.sh <address of the update feed>
#
# Decides which version the current commit is released as. Prints two lines for the release
# workflow:
#
#   state=new         not released yet; `version` is the one to release it as
#   state=released    released already, as `version`
#   state=superseded  part of a newer release, so there is nothing to do
#
# Each release has a tag such as v1.2.3, and nothing is committed. A new version is higher than
# the highest tag's and the published one, which has no tag if it was published by hand: it is
# the higher of these two with the last number raised, or the repository's if that is higher.
# Fails if the published version can't be found out.
set -euo pipefail

feed_url="$1"
cd "$(dirname "$0")/.."
. scripts/versions.sh

# Without all tags, this would give a version that exists already.
if [[ "$(git rev-parse --is-shallow-repository)" != false ]]; then
  echo "error: this needs the whole history with its tags, not a shallow clone." >&2
  exit 1
fi

state=new
version="$(released_versions --points-at HEAD | highest_version)"
if [[ -n "$version" ]]; then
  state=released
elif [[ -n "$(released_versions --contains HEAD | highest_version)" ]]; then
  state=superseded
else
  version="$(scripts/app-version.sh)"
  published="$(scripts/published-version.sh "$feed_url")"
  last="$({ released_versions; echo "$published"; } | highest_version)"
  if [[ -n "$last" ]]; then
    version="$(printf '%s\n' "$version" "$(raise_version "$last")" | highest_version)"
  fi
fi
echo "state=$state"
echo "version=$version"
