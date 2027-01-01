#!/usr/bin/env bash
# Usage: bun run publish [<version>] [--sign | --identity FINGERPRINT] [--notarize PROFILE] [--dry-run] [<other options for the deploy>]
#
# Real releases always sign and notarize, using the rolltop Keychain profile by default.
# Raises the app's version, packages the app and deploys it. Then commits the new version on
# the current branch, as "Release <version>", and never pushes or tags. If anything fails
# before that, the version stays as it was.
#
# The new version is the highest of the repository's, the published one and the last release
# tag's, with the last number raised. To choose a higher one, name it first: 0.2.0. Without an
# answer from the update feed, this stops.
#
# --dry-run packages the app with the new version and checks the deploy, but uploads and
# commits nothing, and leaves the version as it was.
set -euo pipefail

usage() { sed -n '2,/^set /{/^#/s/^# \{0,1\}//p;}' "$0"; }

cd "$(dirname "$0")/.."
. scripts/versions.sh

fail() { printf '%s\n' "error: $1" "${@:2}" >&2; exit 1; }

# The arguments.
wanted=""
if (($#)) && [[ "$1" != -* ]]; then
  wanted="$1"
  shift
  [[ "$wanted" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "\"$wanted\" isn't a version of three numbers, such as 0.2.0."
fi
dry_run="" notarize=""
package=()
deploy=()
while (($#)); do
  argument="$1"
  shift
  case "$argument" in
    --sign) package+=("$argument"); continue ;;
    --identity | --notarize)
      [[ -n "${1:-}" && "$1" != -* ]] || fail "$argument takes a value."
      if [[ "$argument" == --notarize ]]; then notarize=1; fi
      package+=("$argument" "$1"); shift; continue ;;
    --sign=* | --identity=* | --notarize=*) fail "Use a space before the value of ${argument%%=*}." ;;
  esac
  deploy+=("$argument")
  case "$argument" in
    --dry-run) dry_run=1 ;;
    # With these, the deploy would succeed without uploading what was just packaged.
    -h | --help) usage; exit ;;
    -v | --version | --prebuilt*) fail "$argument doesn't work here." ;;
    --dry-run=* | --dryRun* | --no-dry*) fail "write $argument as --dry-run, or leave it out." ;;
  esac
done
[[ -z "$dry_run" || -z "$notarize" ]] || fail "--notarize uploads to Apple. Use --sign for a dry run."
if [[ -z "$dry_run" ]]; then
  [[ -n "$notarize" ]] || package+=(--notarize rolltop)
  [[ "${ROLLTOP_UNSIGNED_UPDATE:-}" != 1 && "${ROLLTOP_WITHOUT_DOWNLOAD:-}" != 1 ]] ||
    fail "A release requires the signed downloads and update feed."
fi
[[ "${ROLLTOP_SAME_VERSION:-}" != 1 ]] || fail "this always raises the version, so ROLLTOP_SAME_VERSION=1 doesn't work here." \
  "To package the published version again, use: ROLLTOP_SAME_VERSION=1 scripts/package-app.sh --notarize rolltop" \
  "Then deploy it with: bun run deploy"

# The files that scripts/set-version.sh changes.
files=(core/Cargo.toml core/Cargo.lock server/Cargo.lock)
# Also the crates' own Cargo.toml: with other dependencies in there, the build would change the
# lock files, and the release would commit that.
changes="$(git status --porcelain -- "${files[@]}" 'core/*/Cargo.toml')"
[[ -z "$changes" ]] || fail "these files have changes that aren't committed:" "$changes" \
  "Commit them. If they are only a new version, left by a publish that was killed, undo them with:" \
  "  git restore --staged --worktree ${files[*]}"
git symbolic-ref --quiet HEAD >/dev/null || fail "no branch is checked out, so the new version couldn't be committed."

# The new version. The address is the one that scripts/bundle-app.sh puts in the app.
old="$(scripts/app-version.sh)"
published="$(scripts/published-version.sh https://rolltop.dev/download/appcast.xml)"
last_release="$(released_versions | highest_version)"
highest="$(printf '%s\n' "$old" ${published:+"$published"} ${last_release:+"$last_release"} | highest_version)"
version="${wanted:-$(raise_version "$highest")}"
is_higher "$version" "$highest" || fail "$version isn't higher than $highest, which is the highest version so far." \
  "The repository has $old, the published version is ${published:-none}, and the last release tag is ${last_release:+v}${last_release:-none}."

# Puts the files back, however this ends, until `keep` is set.
keep="" stage=""
backup="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-publish.XXXXXX")"
clean_up() {
  local status=$? file
  trap '' INT TERM HUP
  set +e
  if [[ -z "$keep" ]]; then
    for file in "${files[@]}"; do
      cmp -s "$backup/$file" "$file" && continue
      if ! cp "$backup/$file" "$file"; then
        echo "error: couldn't put $file back. The original is in $backup." >&2
        exit 1
      fi
    done
    echo "The version is $old again, as before." >&2
    if ((status)) && [[ "$stage" == deploy && -z "$dry_run" ]]; then
      echo "The deploy of $version failed or was interrupted, but it may have gone through. Look at https://rolltop.dev." >&2
      echo "Either way, you can run this again: it chooses a higher version than the published one." >&2
    elif ((status)); then
      echo "Nothing was deployed." >&2
    fi
  fi
  rm -rf "$backup"
  exit "$status"
}
for file in "${files[@]}"; do
  mkdir -p "$backup/$(dirname "$file")"
  cp "$file" "$backup/$file"
done
trap clean_up EXIT
# Bash waits for the running command first. If that one still succeeds, the next check stops.
interrupted=""
trap 'interrupted=130' INT
trap 'interrupted=143' TERM
trap 'interrupted=129' HUP
stop_if_interrupted() { [[ -z "$interrupted" ]] || exit "$interrupted"; }

scripts/set-version.sh "$version"
stop_if_interrupted

scripts/package-app.sh ${package[@]+"${package[@]}"}
stop_if_interrupted

stage=deploy
# Dry runs build local packages but keep them out of the Worker's public assets.
if [[ -n "$dry_run" ]]; then export ROLLTOP_WITHOUT_DOWNLOAD=1; fi
bun run deploy ${deploy[@]+"${deploy[@]}"}

if [[ -n "$dry_run" ]]; then
  echo "This was a dry run: $version was packaged, but not deployed. build/ still has it."
  echo "To deploy $old instead, package it first with scripts/package-app.sh --notarize rolltop."
  exit
fi

# It is published now, also if someone pressed Ctrl-C at the last moment.
keep=1
if ! git commit --quiet -m "Release $version" -- "${files[@]}"; then
  echo "error: $version is deployed, but its version isn't committed. Do that with:" >&2
  echo "  git commit -m 'Release $version' -- ${files[*]}" >&2
  exit 1
fi
echo "Published $version and committed it as \"Release $version\". Nothing was pushed."
