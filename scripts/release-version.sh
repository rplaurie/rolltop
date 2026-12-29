#!/usr/bin/env bash
# Decides which version the current commit is released as. Prints two lines for the release
# workflow:
#
#   state=new         not released yet; `version` is the one to release it as
#   state=released    released already, as `version`
#   state=superseded  part of a newer release, so there is nothing to do
#
# Each release has a tag such as v1.2.3, and nothing is committed: the version is the highest
# tag's with the last number raised, or the repository's if that is higher.
set -euo pipefail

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
  last="$(released_versions | highest_version)"
  if [[ -n "$last" ]]; then
    version="$(printf '%s\n' "$version" "$(raise_version "$last")" | highest_version)"
  fi
fi
echo "state=$state"
echo "version=$version"
