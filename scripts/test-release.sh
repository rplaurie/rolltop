#!/usr/bin/env bash
# Tests the scripts that the release workflow runs, in a temporary clone with a remote in the
# next folder. A stand-in takes the place of `gh`, so nothing contacts GitHub.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-test-release.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com

fail() { echo "FAILED  $*" >&2; exit 1; }
equal() { [[ "$2" == "$3" ]] || fail "$1: expected \"$3\", got \"$2\""; }
contains() { [[ "$2" == *"$3"* ]] || fail "$1: \"$3\" isn't in \"$2\""; }
# Runs a command that has to fail, and prints what it says.
fails() { if "$@" 2>&1; then fail "$* succeeded"; fi; }

# Keeps releases as folders. Like GitHub, it makes the tag when a draft is published.
mkdir "$temp/bin" "$temp/releases"
cat > "$temp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == release ]] || exit 2
command="$2" tag="$3" release="$FAKE_RELEASES/$3"
shift 3
echo "$command $tag" >> "$FAKE_RELEASES.log"
case "$command" in
  view) [[ -d "$release" ]] ;;
  delete) rm -r "$release" ;;
  create)
    mkdir "$release"
    while (($#)); do
      case "$1" in
        --draft) touch "$release/draft"; shift ;;
        --target) echo "$2" > "$release/target"; shift 2 ;;
        --notes-file) cp "$2" "$release/notes"; shift 2 ;;
        --title) shift 2 ;;
        *) cp "$1" "$release/"; shift ;;
      esac
    done
    [[ -z "${FAKE_INTERRUPTED:-}" ]] || exit 1
    ;;
  edit)
    [[ "$*" == --draft=false && -f "$release/draft" ]]
    rm "$release/draft"
    git -C "$FAKE_REMOTE" tag "$tag" "$(cat "$release/target")"
    ;;
  *) exit 2 ;;
esac
GH
chmod +x "$temp/bin/gh"
export PATH="$temp/bin:$PATH" FAKE_RELEASES="$temp/releases" FAKE_REMOTE="$temp/remote.git"

# A repository with only what the scripts read, as it is now, also what isn't committed.
git init --quiet --bare --initial-branch=main "$FAKE_REMOTE"
git clone --quiet "$FAKE_REMOTE" "$temp/clone" 2>/dev/null
cd "$temp/clone"
git checkout --quiet -B main
mkdir -p core app/Resources server/migrations .github/workflows
cp -R "$root/scripts" .
cp "$root/app/Resources/release-notes.md" app/Resources/
printf 'version = "0.1.0"\n' > core/Cargo.toml
echo "create table a;" > server/migrations/0001.sql
echo "on: push" > .github/workflows/ci.yml

# The remote fetches, so that this never pushes anywhere.
commit() {
  git add -A
  git commit --quiet --allow-empty -m "$1"
  git -C "$FAKE_REMOTE" fetch --quiet "$temp/clone" +main:main
}
version_is() { equal "$1" "$(scripts/release-version.sh | tr '\n' ' ')" "state=$2 version=$3 "; }
# What the build job makes.
package() {
  rm -rf "$temp/files"
  mkdir "$temp/files"
  echo "the app $1" > "$temp/files/Rolltop-$1.zip"
  (cd "$temp/files" && shasum -a 256 "Rolltop-$1.zip" > "Rolltop-$1.zip.sha256")
}
release() { scripts/github-release.sh "$1" "$temp/files" 2>/dev/null; }

commit "Start"
version_is "the first release has the repository's version" new 0.1.0
package 0.1.0
equal "the first release" "$(release 0.1.0)" "released=true"
contains "its notes" "$(cat "$FAKE_RELEASES/v0.1.0/notes")" "The first release."
[[ -f "$FAKE_RELEASES/v0.1.0/Rolltop-0.1.0.zip" && -f "$FAKE_RELEASES/v0.1.0/Rolltop-0.1.0.zip.sha256" ]] || fail "a file is missing"
git fetch --quiet --tags
version_is "a run that is started again" released 0.1.0
before="$(wc -l < "$FAKE_RELEASES.log")"
equal "releasing it again" "$(release 0.1.0)" "released=true"
equal "releasing it again asks GitHub for nothing" "$(wc -l < "$FAKE_RELEASES.log")" "$before"

first="$(git rev-parse HEAD)"
commit "Make *lists* faster & thank @someone in #12"
commit "Fix <b>"
version_is "the next version" new 0.1.1
package 0.1.1
echo "changed" >> "$temp/files/Rolltop-0.1.1.zip"
fails release 0.1.1 >/dev/null
[[ ! -d "$FAKE_RELEASES/v0.1.1" ]] || fail "a zip with another checksum was released"

package 0.1.1
FAKE_INTERRUPTED=1 fails release 0.1.1 >/dev/null
[[ -f "$FAKE_RELEASES/v0.1.1/draft" ]] || fail "an interrupted release isn't a draft"
equal "an interrupted release has no tag" "$(git ls-remote --tags origin v0.1.1)" ""
version_is "after an interrupted release" new 0.1.1
equal "the second try" "$(release 0.1.1)" "released=true"
[[ ! -f "$FAKE_RELEASES/v0.1.1/draft" ]] || fail "the release is still a draft"
equal "the tag" "$(git ls-remote --tags origin v0.1.1 | cut -f 1)" "$(git rev-parse HEAD)"
notes="$(cat "$FAKE_RELEASES/v0.1.1/notes")"
at=$'@\xe2\x80\x8b'
contains "the notes" "$notes" "- Make \\*lists\\* faster \\& thank ${at}someone in \\#12
- Fix \\<b\\>"
contains "the notes keep the part about the password" "$notes" "$(cat app/Resources/release-notes.md)"
[[ "$notes" != *Start* ]] || fail "the notes have a commit of the release before"

git fetch --quiet --tags
git checkout --quiet "$first^{commit}"
git tag --delete v0.1.0 >/dev/null
version_is "a commit in a newer release" superseded ""
git fetch --quiet --tags
git checkout --quiet main

git tag v0.1.9 && git tag v0.1.10-test && git tag v0.1.x
commit "After 0.1.9"
version_is "0.1.10 comes after 0.1.9" new 0.1.10
printf 'version = "0.2.0"\n' > core/Cargo.toml
commit "Raise the version"
version_is "a higher version in the repository" new 0.2.0

git -C "$FAKE_REMOTE" tag v0.2.0 "$first"
package 0.2.0
contains "a tag on another commit" "$(fails scripts/github-release.sh 0.2.0 "$temp/files")" "exists already, for another commit"
git -C "$FAKE_REMOTE" tag --delete v0.2.0 >/dev/null

released="$(git rev-parse HEAD)"
echo "on: pull_request" > .github/workflows/ci.yml
commit "Change the workflow"
git checkout --quiet "$released"
equal "a commit before a change of the workflows" "$(release 0.2.0)" "released=false"
[[ ! -d "$FAKE_RELEASES/v0.2.0" ]] || fail "it was released anyway"
git checkout --quiet main

git clone --quiet --depth 1 "file://$FAKE_REMOTE" "$temp/shallow"
contains "a shallow clone" "$(fails "$temp/shallow/scripts/release-version.sh")" "whole history"

contains "migrations that nobody approved" "$(fails scripts/check-migrations.sh "")" "nothing was deployed"
approved="$(git rev-parse HEAD:server/migrations)"
scripts/check-migrations.sh "$approved"
commit "Change something else"
scripts/check-migrations.sh "$approved"
echo "create table b;" > server/migrations/0002.sql
commit "Add a migration"
contains "a new migration" "$(fails scripts/check-migrations.sh "$approved")" "--body $(git rev-parse HEAD:server/migrations)"
git rm --quiet server/migrations/0002.sql
echo "create table c;" > server/migrations/0001.sql
commit "Edit a migration"
fails scripts/check-migrations.sh "$approved" >/dev/null

echo "ok      releases"
