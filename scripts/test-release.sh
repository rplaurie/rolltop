#!/usr/bin/env bash
# Tests the scripts that the release workflow runs, and the one that puts the app on the
# download page, in a temporary clone with a remote in the next folder. A stand-in takes the place of `gh`, so nothing contacts GitHub.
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
# The signing tests exercise the real verifier. Here we check that each publishing
# path calls it for the files about to be uploaded, without a local testing flag.
cat > scripts/verify-downloads.sh <<'VERIFY'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 2 && -f "$2/Rolltop-$1.dmg" && -f "$2/Rolltop-$1.zip" ]]
if [[ -n "${REJECT_DOWNLOADS:-}" ]]; then
  echo "invalid downloads" >&2
  exit 1
fi
VERIFY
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
  local name
  for name in "Rolltop-$1.dmg" "Rolltop-$1.zip"; do
    echo "the app $1 in $name" > "$temp/files/$name"
    (cd "$temp/files" && shasum -a 256 "$name" > "$name.sha256")
  done
}
release() { scripts/github-release.sh "$1" "$temp/files" 2>/dev/null; }

commit "Start"
version_is "the first release has the repository's version" new 0.1.0
package 0.1.0
REJECT_DOWNLOADS=1 fails release 0.1.0 >/dev/null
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
commit "Release 0.2.0"
version_is "a higher version in the repository" new 0.2.0
[[ "$(scripts/release-notes.sh 0.2.0)" != *"Release 0"* ]] || fail "the notes have a commit that only raises the version"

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

# Compare against the last live version, even after later tags and unrelated commits.
cat > "$temp/bin/curl" <<'CURL'
#!/usr/bin/env bash
while [[ "$1" != -o ]]; do shift; done
echo '<sparkle:version>0.1.0</sparkle:version>' > "$2"
echo 200
CURL
chmod +x "$temp/bin/curl"
live="$(scripts/check-version.sh 0.2.1 https://example.com/appcast.xml)"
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

# The download page. There is no key for updates here, so no feed is needed.
version="$(scripts/app-version.sh)"
mkdir -p build server/public
cp "$root/app/Resources/AppIcon.icns" app/Resources/
cp "$root/server/index.template.html" server/
echo "the update" > "build/Rolltop-$version.zip"
contains "a deploy with only a zip, as from before there were disk images" "$(fails scripts/build-site.sh)" \
  "Rolltop-$version.dmg is missing"
mv "build/Rolltop-$version.zip" "build/Rolltop-$version.dmg"
contains "a deploy without a zip" "$(fails scripts/build-site.sh)" "Rolltop-$version.zip is missing"
ROLLTOP_WITHOUT_DOWNLOAD=1 scripts/build-site.sh 2>/dev/null
[[ ! -d server/public/download ]] || fail "a page without the download has a part of it"
echo "the update" > "build/Rolltop-$version.zip"
REJECT_DOWNLOADS=1 fails scripts/build-site.sh >/dev/null
[[ ! -e server/public/download ]] || fail "staged invalid downloads"
ROLLTOP_WITHOUT_DOWNLOAD=1 scripts/build-site.sh 2>/dev/null
[[ ! -e server/public/download ]] || fail "staged local packages in a dry run"
scripts/build-site.sh
equal "the files for download" "$(cd server/public/download && echo *)" "Rolltop-$version.dmg Rolltop-$version.zip"
contains "the link on the page" "$(cat server/public/index.html)" "href=\"/download/Rolltop-$version.dmg\""

# A local deploy must run the build hook, even with old build output on disk.
cat > "$temp/bin/bun" <<'BUN'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_RELEASES.deploy"
BUN
chmod +x "$temp/bin/bun"
fails scripts/deploy.sh --prebuilt >/dev/null
fails scripts/deploy.sh --prebuilt=true >/dev/null
fails scripts/deploy.sh public >/dev/null
ROLLTOP_WITHOUT_DOWNLOAD=1 fails scripts/deploy.sh >/dev/null
[[ ! -e "$FAKE_RELEASES.deploy" ]] || fail "bypassed the download check"
scripts/deploy.sh
scripts/deploy.sh --secrets-file "a file"
ROLLTOP_WITHOUT_DOWNLOAD=1 scripts/deploy.sh --dry-run
equal "local deploys" "$(cat "$FAKE_RELEASES.deploy")" "run --cwd server cf deploy --no-provision
run --cwd server cf deploy --no-provision --secrets-file a file
run --cwd server cf deploy --no-provision --dry-run"

echo "ok      releases"
