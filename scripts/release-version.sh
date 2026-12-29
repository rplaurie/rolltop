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

# Without all tags, this would give a version that exists already.
if [[ "$(git rev-parse --is-shallow-repository)" != false ]]; then
  echo "error: this needs the whole history with its tags, not a shallow clone." >&2
  exit 1
fi

# The highest version among the tags that `git tag` lists with these options.
highest() { git tag "$@" | sed -nE 's/^v([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' | sort -V | tail -n 1; }

state=new
version="$(highest --points-at HEAD)"
if [[ -n "$version" ]]; then
  state=released
elif [[ -n "$(highest --contains HEAD)" ]]; then
  state=superseded
else
  version="$(scripts/app-version.sh)"
  last="$(highest)"
  if [[ -n "$last" ]]; then
    version="$(printf '%s\n' "$version" "${last%.*}.$((${last##*.} + 1))" | sort -V | tail -n 1)"
  fi
fi
echo "state=$state"
echo "version=$version"
