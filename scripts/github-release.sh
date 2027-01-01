#!/usr/bin/env bash
# Usage: scripts/github-release.sh <version> <folder with the .dmg, the .zip and their checksums> <address of the update feed>
#
# Releases the current commit on GitHub. The release is a draft until all files are there, and
# publishing it creates the tag, so there is never half a release. Does nothing if this commit
# is released already, and fails if this version or a higher one was published by hand since it
# was chosen. The release workflow runs it on Linux, with GH_TOKEN, GH_REPO and ROLLTOP_VERIFIED,
# which names the files that a Mac has verified: see scripts/check-downloads.sh.
#
# Prints `released=true`, or `released=false` if a later run has to release this commit.
set -euo pipefail

version="$1"
folder="$(cd "$2" && pwd)"
feed_url="$3"
cd "$(dirname "$0")/.."
. scripts/versions.sh

tag="v$version"
commit="$(git rev-parse HEAD)"

# Prints the commit that the tag is on, on GitHub. Prints nothing if there is no such tag.
tagged() { git ls-remote --tags origin "refs/tags/$tag" | cut -f 1; }

existing="$(tagged)"
if [[ "$existing" == "$commit" ]]; then
  echo "$tag is released already." >&2
  echo "released=true"
  exit
elif [[ -n "$existing" ]]; then
  echo "error: $tag exists already, for another commit: $existing" >&2
  exit 1
fi

# GitHub doesn't let a workflow tag a commit whose workflows differ from those on main.
git fetch --quiet origin main
if ! git diff --quiet HEAD FETCH_HEAD -- .github/workflows; then
  echo "::notice::The workflows have changed on main since this commit. The run for the newer commit releases both." >&2
  echo "released=false"
  exit
fi

files=()
for name in "Rolltop-$version.dmg" "Rolltop-$version.zip"; do
  (cd "$folder" && shasum -a 256 --check "$name.sha256" >&2)
  files+=("$folder/$name" "$folder/$name.sha256")
done

# Checksums alone don't establish who signed an app or whether Apple accepted it.
scripts/check-downloads.sh "$version" "$folder" >&2

# Before there is a tag, which would keep this commit at this version.
published="$(scripts/published-version.sh "$feed_url")"
if [[ -n "$published" ]] && ! is_higher "$version" "$published"; then
  echo "error: $published was published by hand while this run made $version, so nothing was released." >&2
  echo "Run all jobs again to release this commit with a higher version." >&2
  exit 1
fi

notes="$(mktemp "${TMPDIR:-/tmp}/rolltop-notes.XXXXXX")"
trap 'rm -f "$notes"' EXIT
scripts/release-notes.sh "$version" > "$notes"

# Left by a run that was interrupted. There is no tag, so it was never published.
if gh release view "$tag" >/dev/null 2>&1; then
  gh release delete "$tag" --yes >&2
fi
gh release create "$tag" --draft --target "$commit" --title "Rolltop $version" --notes-file "$notes" \
  "${files[@]}" >&2
gh release edit "$tag" --draft=false >&2

if [[ "$(tagged)" != "$commit" ]]; then
  echo "error: $tag isn't on $commit after the release." >&2
  exit 1
fi
echo "released=true"
