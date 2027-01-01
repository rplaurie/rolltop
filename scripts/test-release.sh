#!/usr/bin/env bash
# Tests the scripts that the release workflow runs on Linux, and the steps of ci.yml around
# them, in a temporary clone with a remote in the next folder. Stand-ins take the places of `gh`,
# `curl` and what only a Mac can do, so nothing contacts GitHub or reads the real update feed.
# scripts/test-site.sh tests the download page, and scripts/test-workflow.ts which job runs when.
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
if [[ "$1" == api ]]; then
  # One answer for each question about the jobs, and then nothing but the last.
  [[ "$2" == "repos/rplaurie/rolltop/actions/runs/7/jobs?"* && "$4" == *'"worker"'* ]] || exit 2
  head -n 1 "$FAKE_JOBS"
  [[ "$(wc -l < "$FAKE_JOBS")" -le 1 ]] || { tail -n +2 "$FAKE_JOBS" > "$FAKE_JOBS.new" && mv "$FAKE_JOBS.new" "$FAKE_JOBS"; }
  exit
fi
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
  download)
    while (($#)); do
      case "$1" in
        --dir) to="$2"; shift 2 ;;
        --pattern) pattern="$2"; shift 2 ;;
        *) exit 2 ;;
      esac
    done
    mkdir -p "$to"
    cp "$release"/$pattern "$to/"
    ;;
  *) exit 2 ;;
esac
GH
# The published feed is a file, and another has the status that the server answers with.
mkdir "$temp/feed"
cat > "$temp/bin/curl" <<'CURL'
#!/usr/bin/env bash
[[ "${!#}" == https://example.com/appcast.xml ]] || exit 2
while [[ "$1" != -o ]]; do shift; done
echo asked >> "$FAKE_FEED/log"
cp "$FAKE_FEED/appcast.xml" "$2"
cat "$FAKE_FEED/status"
[[ "$(cat "$FAKE_FEED/status")" != 000 && ! -f "$FAKE_FEED/cut" ]] || exit 18
CURL
# The release is made on Linux, whatever runs these tests. So nothing may ask for Apple's tools.
printf '#!/bin/sh\necho Linux\n' > "$temp/bin/uname"
chmod +x "$temp/bin/"*
export FAKE_FEED="$temp/feed" feed_url=https://example.com/appcast.xml
answers() { printf '%s' "$1" > "$FAKE_FEED/status"; }
# Publishes a version by hand: the feed names it, and has no zip that these tests know.
by_hand() { answers 200; echo "<sparkle:version>$1</sparkle:version>" > "$FAKE_FEED/appcast.xml"; }
touch "$FAKE_FEED/appcast.xml" "$FAKE_FEED/log"
answers 404
export PATH="$temp/bin:$PATH" FAKE_RELEASES="$temp/releases" FAKE_REMOTE="$temp/remote.git"

# A repository with only what the scripts read, as it is now, also what isn't committed.
git init --quiet --bare --initial-branch=main "$FAKE_REMOTE"
git clone --quiet "$FAKE_REMOTE" "$temp/clone" 2>/dev/null
cd "$temp/clone"
git checkout --quiet -B main
mkdir -p core app/Resources server/migrations .github/workflows
cp -R "$root/scripts" .
printf '#!/bin/sh\necho "Linux ran the verifier" >&2\nexit 1\n' > scripts/verify-downloads.sh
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
version_is() { equal "$1" "$(scripts/release-version.sh "$feed_url" | tr '\n' ' ')" "state=$2 version=$3 "; }
# What the Mac says that has verified the downloads in this folder.
verified() { scripts/hash-files.sh "$1" "$temp/files" "Rolltop-$1.dmg" "Rolltop-$1.zip"; }
# What the sign job makes and the verify job has verified.
package() {
  rm -rf "$temp/files"
  mkdir "$temp/files"
  local name
  for name in "Rolltop-$1.dmg" "Rolltop-$1.zip"; do
    echo "the app $1 in $name" > "$temp/files/$name"
    (cd "$temp/files" && shasum -a 256 "$name" > "$name.sha256")
  done
  ROLLTOP_VERIFIED="$(verified "$1")"
  export ROLLTOP_VERIFIED
}
release() { scripts/github-release.sh "$1" "$temp/files" "$feed_url" 2>/dev/null; }

commit "Start"
version_is "the first release has the repository's version" new 0.1.0
package 0.1.0
# The release takes only the files that a Mac has verified, for this commit and version.
try_release() { fails scripts/github-release.sh 0.1.0 "$temp/files" "$feed_url"; }
good="$ROLLTOP_VERIFIED"
contains "a line for each file" "$good" "$(git rev-parse HEAD) 0.1.0 Rolltop-0.1.0.dmg="
contains "downloads that no Mac has verified" "$(ROLLTOP_VERIFIED="" try_release)" "none has verified these"
for ROLLTOP_VERIFIED in "${good% *}" "${good/ 0.1.0 / 0.1.1 }" "${good/ /0 }" "$good "; do
  contains "a line for other files" "$(try_release)" "aren't the files that were checked"
done
ROLLTOP_VERIFIED="$good"
for file in dmg zip; do
  # With a checksum that fits the other file.
  echo "another app" > "$temp/files/Rolltop-0.1.0.$file"
  (cd "$temp/files" && shasum -a 256 "Rolltop-0.1.0.$file" > "Rolltop-0.1.0.$file.sha256")
  contains "another .$file with its own checksum" "$(try_release)" "aren't the files that were checked"
  rm "$temp/files/Rolltop-0.1.0.$file"
  try_release >/dev/null
  package 0.1.0
done
[[ ! -e "$FAKE_RELEASES.log" ]] || fail "contacted GitHub with invalid downloads"
equal "the first release" "$(release 0.1.0)" "released=true"
contains "its notes" "$(cat "$FAKE_RELEASES/v0.1.0/notes")" "The first release."
equal "its files" "$(cd "$FAKE_RELEASES/v0.1.0" && echo Rolltop*)" \
  "Rolltop-0.1.0.dmg Rolltop-0.1.0.dmg.sha256 Rolltop-0.1.0.zip Rolltop-0.1.0.zip.sha256"
git fetch --quiet --tags
version_is "a run that is started again" released 0.1.0
before="$(wc -l < "$FAKE_RELEASES.log")"
equal "releasing it again" "$(release 0.1.0)" "released=true"
equal "releasing it again asks GitHub for nothing" "$(wc -l < "$FAKE_RELEASES.log")" "$before"

first="$(git rev-parse HEAD)"
commit "Make *lists* faster & thank @someone in #12"
commit "Fix <b>"
commit "Release 0.1.1"
version_is "the next version" new 0.1.1
for file in dmg zip; do
  package 0.1.1
  echo "changed" >> "$temp/files/Rolltop-0.1.1.$file"
  fails release 0.1.1 >/dev/null
  [[ ! -d "$FAKE_RELEASES/v0.1.1" ]] || fail "a .$file with another checksum was released"
done

# Someone publishes by hand while the workflow builds.
package 0.1.1
by_hand 0.1.1
before="$(wc -l < "$FAKE_RELEASES.log")"
contains "the same version by hand" "$(fails scripts/github-release.sh 0.1.1 "$temp/files" "$feed_url")" "Run all jobs again"
by_hand 0.1.2
fails release 0.1.1 >/dev/null
answers 500
contains "a release without the feed" "$(fails scripts/github-release.sh 0.1.1 "$temp/files" "$feed_url")" "couldn't read"
equal "these releases ask GitHub for nothing" "$(wc -l < "$FAKE_RELEASES.log")" "$before"
by_hand 0.1.0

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
# A release that stopped halfway keeps its version, whatever is published.
answers 500
: > "$FAKE_FEED/log"
version_is "a tagged commit without the feed" released 0.1.1
by_hand 0.3.0
version_is "a tagged commit after a release by hand" released 0.1.1
git checkout --quiet "$first^{commit}"
git tag --delete v0.1.0 >/dev/null
version_is "a commit in a newer release" superseded ""
equal "only a new version needs the feed" "$(cat "$FAKE_FEED/log")" ""
answers 404
git fetch --quiet --tags
git checkout --quiet main

git tag v0.1.9 && git tag v0.1.10-test && git tag v0.1.x
commit "After 0.1.9"
version_is "0.1.10 comes after 0.1.9" new 0.1.10
printf 'version = "0.2.0"\n' > core/Cargo.toml
commit "Release 0.2.0"
version_is "a higher version in the repository" new 0.2.0

# The published version counts too, and may have no tag.
by_hand 0.1.9
version_is "the repository is higher than the tag and the feed" new 0.2.0
by_hand 0.2.0
version_is "the repository's version is live" new 0.2.1
by_hand 0.2.9
version_is "the feed is the highest" new 0.2.10
git tag v0.2.11 HEAD~
version_is "the tag is higher than the feed" new 0.2.12
by_hand 0.3.4
version_is "the feed is higher than the tag" new 0.3.5
git tag --delete v0.2.11 >/dev/null
# Nothing is chosen without knowing the published version.
for status in 000 403 500; do
  answers "$status"
  output="$(fails scripts/release-version.sh "$feed_url")"
  contains "the status $status" "$output" "so the published version isn't known"
  [[ "$output" != *version=* ]] || fail "chose a version with the status $status"
done
by_hand 0.3.4
touch "$FAKE_FEED/cut"
contains "a feed that was cut off" "$(fails scripts/release-version.sh "$feed_url")" "isn't known"
rm "$FAKE_FEED/cut"
echo "<html>Just a moment</html>" > "$FAKE_FEED/appcast.xml"
contains "a page that isn't the feed" "$(fails scripts/release-version.sh "$feed_url")" "names no version"
answers 404
version_is "a server without a feed" new 0.2.0
[[ "$(scripts/release-notes.sh 0.2.0)" != *"Release 0"* ]] || fail "the notes have a commit that only raises the version"

git -C "$FAKE_REMOTE" tag v0.2.0 "$first"
package 0.2.0
contains "a tag on another commit" "$(fails scripts/github-release.sh 0.2.0 "$temp/files" "$feed_url")" "exists already, for another commit"
git -C "$FAKE_REMOTE" tag --delete v0.2.0 >/dev/null

released="$(git rev-parse HEAD)"
echo "on: pull_request" > .github/workflows/ci.yml
commit "Change the workflow"
git checkout --quiet "$released"
equal "a commit before a change of the workflows" "$(release 0.2.0)" "released=false"
[[ ! -d "$FAKE_RELEASES/v0.2.0" ]] || fail "it was released anyway"
git checkout --quiet main

git clone --quiet --depth 1 "file://$FAKE_REMOTE" "$temp/shallow"
contains "a shallow clone" "$(fails "$temp/shallow/scripts/release-version.sh" "$feed_url")" "whole history"

# Compare against the last live version, even after later tags and unrelated commits.
by_hand 0.1.0
live="$(scripts/check-version.sh 0.2.1 "$feed_url")"
equal "version used to compare migrations" "$live" 0.1.0
equal "first deploy" "$(scripts/check-migrations.sh "")" true
equal "manual version without a tag" "$(scripts/check-migrations.sh 0.1.8)" true
equal "same migrations" "$(scripts/check-migrations.sh 0.1.0)" false
echo "notes" > server/migrations/README.md
commit "Document the migrations"
equal "only SQL counts" "$(scripts/check-migrations.sh 0.1.0)" false
echo "create table b;" > server/migrations/0002.sql
commit "Add a migration"
git tag v0.2.1
commit "Change something else"
equal "the release with new SQL never went live" "$(scripts/check-migrations.sh "$live")" true
equal "after a successful deploy" "$(scripts/check-migrations.sh 0.2.1)" false
git rm --quiet server/migrations/0002.sql
commit "Delete a migration"
contains "a deleted migration" "$(fails scripts/check-migrations.sh 0.2.1)" "add a new migration"
echo "create table c;" > server/migrations/0001.sql
commit "Edit a migration"
contains "an edited migration" "$(fails scripts/check-migrations.sh 0.1.0)" "add a new migration"

# What the publish job checks at its start and right before the deploy, with the zip on GitHub.
package 0.2.1
zip="$temp/files/Rolltop-0.2.1.zip"
# Deploys a zip as this version.
deployed() {
  answers 200
  bun "$root/scripts/sign-test-feed.ts" "$temp/update.key" app/Resources/update-key.txt "$1" "$2" "$FAKE_FEED/appcast.xml"
}
deployed 0.2.1 "$zip"
equal "a run that stopped after the deploy" "$(scripts/check-version.sh 0.2.1 "$feed_url" "$zip" 2>/dev/null)" 0.2.1
# As long as the released zip, so that only the signature differs.
tr 'a' 'b' < "$zip" > "$temp/other.zip"
deployed 0.2.1 "$temp/other.zip"
contains "another build of the live version" "$(fails scripts/check-version.sh 0.2.1 "$feed_url" "$zip")" "It stays as it is"
by_hand 0.2.1
contains "a live version whose build isn't known" "$(fails scripts/check-version.sh 0.2.1 "$feed_url" "$zip")" "It stays as it is"
deployed 0.2.2 "$zip"
contains "a higher live version" "$(fails scripts/check-version.sh 0.2.1 "$feed_url" "$zip")" "0.2.2 is published already"
by_hand 0.2.0
equal "a run that stopped before the deploy" "$(scripts/check-version.sh 0.2.1 "$feed_url" "$zip")" 0.2.0
answers 404
equal "the first deploy to a server" "$(scripts/check-version.sh 0.2.1 "$feed_url" "$zip" 2>/dev/null)" ""
answers 500
status=0
scripts/check-version.sh 0.2.1 "$feed_url" "$zip" >/dev/null 2>&1 || status=$?
equal "a deploy without the feed" "$status" 3
rm app/Resources/update-key.txt

# Stand in for D1. This must never use a real database or Cloudflare credentials.
cat > server/cloudflare.config.ts <<'TS'
export default { worker: { env: { DB: { id: "test-database" } } } };
TS
cat > "$temp/bin/bunx" <<'CF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2 $3 $5" == "cf d1 migrations test-database" && -d migrations ]]
echo "$4" >> "$D1/log"
case "$4" in
  list)
    [[ ! -f "$D1/offline" ]] || exit 1
    if [[ -f "$D1/invalid" ]]; then echo '{}'; exit; fi
    if [[ -f "$D1/pending" ]]; then echo '[{"Name":"0002.sql"}]'; else echo '[]'; fi ;;
  apply)
    [[ ! -f "$D1/fail" ]] || exit 1
    if [[ ! -f "$D1/incomplete" ]]; then rm "$D1/pending"; fi ;;
  *) exit 2 ;;
esac
CF
chmod +x "$temp/bin/bunx"
(
  export D1="$temp" CLOUDFLARE_ACCOUNT_ID=test CLOUDFLARE_API_TOKEN=test
  CLOUDFLARE_API_TOKEN="" fails scripts/apply-migrations.sh >/dev/null
  [[ ! -e "$D1/log" ]] || fail "contacted D1 without a token"
  touch "$D1/offline"
  fails scripts/apply-migrations.sh >/dev/null
  equal "failed to list migrations" "$(cat "$D1/log")" list
  rm "$D1/offline"
  touch "$D1/invalid"
  fails scripts/apply-migrations.sh >/dev/null
  equal "unexpected response stops before apply" "$(cat "$D1/log")" $'list\nlist'
  rm "$D1/invalid"
  touch "$D1/pending" "$D1/fail"
  fails scripts/apply-migrations.sh >/dev/null
  rm "$D1/fail"
  touch "$D1/incomplete"
  contains "incomplete application" "$(fails scripts/apply-migrations.sh)" "still has unapplied migrations"
  rm "$D1/incomplete"
  : > "$D1/log"
  scripts/apply-migrations.sh
  equal "apply and verify" "$(cat "$D1/log")" $'list\napply\nlist'
  : > "$D1/log"
  scripts/apply-migrations.sh >/dev/null
  equal "retry after successful migration" "$(cat "$D1/log")" list
)

# The tests on the Mac wait for the Worker.
(
  export FAKE_JOBS="$temp/jobs" GITHUB_REPOSITORY=rplaurie/rolltop GITHUB_RUN_ID=7 ROLLTOP_POLL_SECONDS=0
  # Without an answer, as when GitHub can't be reached, it asks again.
  printf '%s\n' "queued " "" "in_progress " "completed success" > "$FAKE_JOBS"
  contains "waiting for a job" "$(scripts/wait-for-job.sh worker)" "seconds for the job \"worker\""
  equal "it waits to the end" "$(cat "$FAKE_JOBS")" "completed success"
  for end in failure cancelled skipped; do
    printf '%s\n' "in_progress " "completed $end" > "$FAKE_JOBS"
    contains "a job that ends with $end" "$(fails scripts/wait-for-job.sh worker)" "didn't succeed: $end"
  done
)

# A release from start to end, with the commands that are in ci.yml. Each job has only what it
# gets from others: their outputs, and the files in $temp/artifacts.
real_bun="$(command -v bun)"
cat > "$temp/bin/bun" <<BUN
#!/usr/bin/env bash
[[ "\$*" == "install --frozen-lockfile" ]] || exec "$real_bun" "\$@"
BUN
cat > "$temp/bin/bunx" <<'CF'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  "cf build") ../scripts/build-site.sh ;;
  "cf deploy --prebuilt --no-provision") echo "deployed $(cd public/download && echo Rolltop*)" >> "$DEPLOYS" ;;
  *) exit 2 ;;
esac
CF
printf '#!/bin/sh\n[ "$1 $2" = "install worker-build" ]\n' > "$temp/bin/cargo"
chmod +x "$temp/bin/"*
cat > scripts/verify-downloads.sh <<'VERIFY'
#!/usr/bin/env bash
[[ "$(uname -s)" == Darwin && -z "${REJECT_DOWNLOADS:-}" && -f "$2/Rolltop-$1.dmg" && -f "$2/Rolltop-$1.zip" ]]
VERIFY
mkdir -p server/public "$temp/artifacts" core/rolltop-a
# For scripts/set-version.sh.
printf 'name = "rolltop-a"\nversion.workspace = true\n' > core/rolltop-a/Cargo.toml
printf 'name = "rolltop-a"\nversion = "0.2.0"\n' | tee core/Cargo.lock > server/Cargo.lock
cp "$root/app/Resources/AppIcon.icns" app/Resources/
cp "$root/server/index.template.html" server/
bun "$root/scripts/sign-test-feed.ts" "$temp/update.key" app/Resources/update-key.txt 0.0.0 /dev/null /dev/null
commit "Release from the workflow"
export DEPLOYS="$temp/deploys" FEED_URL="$feed_url" GITHUB_OUTPUT="$temp/output" GITHUB_STEP_SUMMARY="$temp/summary"
unset ROLLTOP_VERIFIED VERSION

# Runs a step of a job, as GitHub does.
step() { : > "$GITHUB_OUTPUT"; bash --noprofile --norc -eo pipefail -c "$(bun "$root/scripts/test-workflow.ts" "$1" "$2")" 2>&1; }
# The same on a Mac.
mac_step() { (mkdir "$temp/mac" && printf '#!/bin/sh\necho Darwin\n' > "$temp/mac/uname" && chmod +x "$temp/mac/uname"
  trap 'rm -r "$temp/mac"' EXIT; PATH="$temp/mac:$PATH"; step "$@"); }
output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }
new_job() { rm -rf build release server/public/download; mkdir build release; }

answers 404
new_job
step version "Choose the version" >/dev/null
equal "the state of a new version" "$(output state)" new
VERSION="$(output version)"
export VERSION
package "$VERSION"
unset ROLLTOP_VERIFIED
downloads=("Rolltop-$VERSION.dmg" "Rolltop-$VERSION.zip")

new_job
cp "$temp/files/"* release/
REJECT_DOWNLOADS=1 fails mac_step verify "Verify the downloads" >/dev/null
equal "a failed verification says nothing" "$(cat "$GITHUB_OUTPUT")" ""
mac_step verify "Verify the downloads" >/dev/null
verified="$(output verified)"
contains "what the Mac verified" "$verified" "$(git rev-parse HEAD) $VERSION Rolltop-$VERSION.dmg="

ROLLTOP_VERIFIED="" fails step release "Release on GitHub" >/dev/null
equal "a release without a verification" "$(output released)" ""
ROLLTOP_VERIFIED="$verified" step release "Release on GitHub" >/dev/null
equal "the release" "$(output released)" true

new_job
contains "publishing isn't set up" "$(SPARKLE_PRIVATE_KEY=true CLOUDFLARE_API_TOKEN=false CLOUDFLARE_ACCOUNT_ID=true \
  step prepare "Check whether publishing is set up")" "::notice title=Not published::Rolltop $VERSION is on GitHub"
equal "without a secret" "$(output ready)" false
SPARKLE_PRIVATE_KEY=true CLOUDFLARE_API_TOKEN=true CLOUDFLARE_ACCOUNT_ID=true step prepare "Check whether publishing is set up"
equal "with all secrets" "$(output ready)" true
by_hand 9.9.9
contains "a higher version is live" "$(fails step prepare "Get the released app")" "9.9.9 is published already"
new_job
answers 500
fails step prepare "Get the released app" >/dev/null
new_job
answers 404
step prepare "Get the released app" >/dev/null
equal "the first deploy migrates" "$(output migrate)" true
files="$(output files)"
cp build/release-notes.md "build/${downloads[0]}" "build/${downloads[1]}" "$temp/artifacts/"

for file in release-notes.md "${downloads[@]}"; do
  new_job
  cp "$temp/artifacts/"* build/
  echo "changed" >> "build/$file"
  contains "a changed $file on the Mac" "$(FILES="$files" fails mac_step feed "Verify the downloads")" "aren't the files that were checked"
done
new_job
cp "$temp/artifacts/"* build/
FILES="$files" REJECT_DOWNLOADS=1 fails mac_step feed "Verify the downloads" >/dev/null
equal "a failed verification of what is on GitHub" "$(output verified)" ""
FILES="$files" mac_step feed "Verify the downloads" >/dev/null
verified="$(output verified)"
bun "$root/scripts/sign-test-feed.ts" "$temp/update.key" "$temp/public" "$VERSION" "build/${downloads[1]}" "$temp/artifacts/appcast.xml"

for file in "${downloads[@]}"; do
  new_job
  cp "$temp/artifacts/"* build/
  echo "changed" >> "build/$file"
  contains "a changed $file on the page" "$(ROLLTOP_VERIFIED="$verified" fails step publish "Build the Worker and the download page")" \
    "aren't the files that were checked"
  [[ ! -e server/public/download ]] || fail "a changed $file is on the page"
done
new_job
cp "$temp/artifacts/"* build/
ROLLTOP_VERIFIED="$verified" step publish "Build the Worker and the download page" >/dev/null
equal "the version on the page" "$(scripts/app-version.sh)" "$VERSION"
by_hand 9.9.9
contains "someone publishes during the build" "$(fails step publish "Check the live version again")" "9.9.9 is published already"
answers 404
step publish "Check the live version again" >/dev/null
(cd server && step publish "Deploy")
equal "the deploy" "$(cat "$DEPLOYS")" "deployed ${downloads[*]}"
git checkout --quiet -- core server/Cargo.lock

# A run that is started again after that.
git fetch --quiet --tags
answers 200
cp "$temp/artifacts/appcast.xml" "$FAKE_FEED/"
new_job
step version "Choose the version" >/dev/null
equal "a retry" "$(output state) $(output version)" "released $VERSION"
ROLLTOP_VERIFIED="" step release "Release on GitHub" >/dev/null
equal "a retry needs no new files" "$(output released)" true
step prepare "Get the released app" >/dev/null
equal "a retry after the deploy has nothing to migrate" "$(output migrate)" false
equal "a retry publishes the same files" "$(output files | tr ' ' '\n' | grep -v release-notes)" "$(tr ' ' '\n' <<< "$verified")"
commit "Something newer"
git tag v9.0.0
git checkout --quiet HEAD~
git tag --delete "v$VERSION" >/dev/null
contains "a commit in a newer release" "$(step version "Choose the version")" "::notice::This commit is part of a newer release"
equal "its state" "$(output state)" superseded

echo "ok      releases"
