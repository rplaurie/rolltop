#!/usr/bin/env bash
# Tests scripts/publish.sh in a temporary repository. Stand-ins take the places of curl, bun
# and scripts/package-app.sh, so nothing is downloaded, packaged or deployed. The version is
# raised for real, by scripts/set-version.sh. That is also tested with this project's own crates.
#
# With --short, runs only the first tests: a success, interruptions and raising the version.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-test-publish.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
unset ROLLTOP_SAME_VERSION ROLLTOP_WITHOUT_DOWNLOAD ROLLTOP_UNSIGNED_UPDATE

fail() { echo "FAILED  $*" >&2; [[ ! -f "$temp/output" ]] || cat "$temp/output" >&2; exit 1; }
equal() { [[ "$2" == "$3" ]] || fail "$1: expected \"$3\", got \"$2\""; }
contains() { [[ "$2" == *"$3"* ]] || fail "$1: \"$3\" isn't in \"$2\""; }

export FAKE="$temp/fake"
mkdir "$temp/bin" "$FAKE" "$temp/repository"
# The feed: its status is in one file and the version it offers in another.
cat > "$temp/bin/curl" <<'CURL'
#!/usr/bin/env bash
while (($#)); do
  [[ "$1" != -o ]] || out="$2"
  shift
done
echo "<sparkle:version>$(cat "$FAKE/published")</sparkle:version>" > "$out"
cat "$FAKE/status"
[[ "$(cat "$FAKE/status")" != 000 ]] || exit 6
CURL
# What the next two have in common: they say what they were run with, and then fail or wait to
# be interrupted, if the test wants that.
cat > "$temp/bin/fake-step" <<'STEP'
#!/usr/bin/env bash
echo "$* at $(scripts/app-version.sh)" >> "$FAKE/log"
case "$(cat "$FAKE/$1" 2>/dev/null)" in
  fail) exit 1 ;;
  wait) touch "$FAKE/waiting"; exec sleep 20 ;;
  finish) trap 'exit 0' INT; touch "$FAKE/waiting"; for _ in {1..200}; do sleep 0.1; done ;;
esac
STEP
cat > "$temp/bin/bun" <<'BUN'
#!/usr/bin/env bash
[[ "$1 $2" == "run deploy" ]] || exit 2
shift
exec fake-step "$@"
BUN
chmod +x "$temp/bin/"*
export PATH="$temp/bin:$PATH"

cd "$temp/repository"
git init --quiet --initial-branch=main
cp -R "$root/scripts" .
printf '#!/usr/bin/env bash\nexec fake-step package "$@"\n' > scripts/package-app.sh
mkdir -p core/rolltop-a/src core/rolltop-b/src server/src
touch core/rolltop-a/src/lib.rs core/rolltop-b/src/lib.rs server/src/lib.rs
cat > core/Cargo.toml <<'TOML'
[workspace]
resolver = "3"
members = ["rolltop-a", "rolltop-b"]

[workspace.package]
version = "0.1.2"

[workspace.dependencies]
rolltop-a = { path = "rolltop-a" }
TOML
printf '[package]\nname = "rolltop-a"\nversion.workspace = true\n' > core/rolltop-a/Cargo.toml
printf '[package]\nname = "rolltop-b"\nversion.workspace = true\n\n[dependencies]\nrolltop-a.workspace = true\n' > core/rolltop-b/Cargo.toml
printf '[package]\nname = "rolltop-server"\nversion = "0.1.0"\n\n[dependencies]\nrolltop-a = { path = "../core/rolltop-a" }\n\n[workspace]\n' > server/Cargo.toml
for folder in core server; do cargo update --quiet --offline --workspace --manifest-path "$folder/Cargo.toml"; done
echo "a note" > notes.txt
git add -A
git commit --quiet -m "Start"
start="$(git rev-parse HEAD)"

# Starts each test from the first commit, without tags or a published version.
begin() {
  what="$1"
  git tag | while read -r tag; do git tag --delete "$tag" >/dev/null; done
  git reset --quiet --hard "$start"
  rm -rf "$FAKE"
  mkdir "$FAKE"
  echo 404 > "$FAKE/status"
  touch "$FAKE/log" "$FAKE/published"
}
publish() { scripts/publish.sh "$@" > "$temp/output" 2>&1 || fail "$what: it failed"; }
publish_fails() { if scripts/publish.sh "$@" > "$temp/output" 2>&1; then fail "$what: it succeeded"; fi; }
# Sends Ctrl-C to it and all it started, as a terminal does, once a step waits. Perl makes
# sure that it listens to that, also if these tests run in the background.
interrupt() {
  set -m
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' scripts/publish.sh > "$temp/output" 2>&1 &
  set +m
  local pid=$! tries=0
  until [[ -f "$FAKE/waiting" ]]; do
    ((++tries < 300)) || { kill -KILL -- "-$pid"; fail "$what: nothing waited"; }
    sleep 0.1
  done
  kill -INT -- "-$pid"
  status=0
  wait "$pid" || status=$?
}
said() { contains "$what" "$(cat "$temp/output")" "$1"; }
steps() { equal "$what: the steps" "$(cat "$FAKE/log")" "$1"; }
unchanged() {
  equal "$what: the changes" "$(git status --porcelain)" "${1:-}"
  equal "$what: the commit" "$(git rev-parse HEAD)" "${2:-$start}"
}
committed() {
  equal "$what: the commit" "$(git log -1 --format=%s)" "Release $1"
  equal "$what: its files" "$(git show --format= --name-only | tr '\n' ' ')" \
    "core/Cargo.lock core/Cargo.toml server/Cargo.lock "
  equal "$what: the version" "$(scripts/app-version.sh)" "$1"
  equal "$what: the tags" "$(git tag --points-at HEAD)" ""
}
nl=$'\n'

begin "a success"
echo "more" >> notes.txt
echo "new" > staged.txt
git add staged.txt
publish --secrets-file "a file"
steps "package --notarize rolltop at 0.1.3${nl}deploy --secrets-file a file at 0.1.3"
committed 0.1.3
equal "$what: other changes stay" "$(git status --porcelain)" " M notes.txt${nl}A  staged.txt"
publish
committed 0.1.4

for step in package deploy; do
  begin "an interrupted $step"
  echo wait > "$FAKE/$step"
  interrupt
  [[ "$status" != 0 ]] || fail "$what: it succeeded"
  said "The version is 0.1.2 again"
  unchanged
done

begin "a package that ends well in spite of an interruption"
echo finish > "$FAKE/package"
interrupt
equal "$what: the status" "$status" 130
steps "package --notarize rolltop at 0.1.3"
unchanged

begin "a deploy that ends well in spite of an interruption"
echo finish > "$FAKE/deploy"
interrupt
equal "$what: the status" "$status" 0
committed 0.1.3

# This project's crates, without their code. Raising the version may change nothing but that,
# such as the version of a dependency. It gets by without the network and what Cargo has
# downloaded; the check after it needs the latter.
what="this project's crates"
mkdir "$temp/project"
cp -R "$root/scripts" "$temp/project"
(cd "$root" && printf '%s\n' core/Cargo.lock server/Cargo.lock core/Cargo.toml core/*/Cargo.toml server/Cargo.toml) > "$temp/manifests"
while read -r file; do
  mkdir -p "$temp/project/$(dirname "$file")/src"
  touch "$temp/project/$(dirname "$file")/src/lib.rs"
  cp "$root/$file" "$temp/project/$file"
done < "$temp/manifests"
cd "$temp/project"
old="$(scripts/app-version.sh)"
CARGO_HOME="$temp/no-crates" CARGO_NET_OFFLINE=true scripts/set-version.sh 999.0.0 >/dev/null
while read -r file; do
  case "$file" in
    core/Cargo.toml | */Cargo.lock) expected="< version = \"$old\"${nl}> version = \"999.0.0\"" ;;
    *) expected="" ;;
  esac
  equal "$what: the changes in $file" "$(diff "$root/$file" "$file" | grep '^[<>]' | sort -u)" "$expected"
done < "$temp/manifests"
for folder in core server; do
  cargo update --quiet --workspace --locked --offline --manifest-path "$folder/Cargo.toml" ||
    fail "$what: Cargo wants another $folder/Cargo.lock"
done
cd "$temp/repository"

# What is above differs the most between macOS's old bash and tools and others.
if [[ "${1:-}" == --short ]]; then
  echo "ok      publishing by hand, in short"
  exit
fi

begin "only the packager gets signing options"
publish --sign --dry-run
steps "package --sign at 0.1.3${nl}deploy --dry-run at 0.1.3"
unchanged
publish_fails --identity
publish_fails --notarize --dry-run
publish_fails --notarize "My Profile" --dry-run

begin "signing options cannot skip notarization"
publish --sign
steps "package --sign --notarize rolltop at 0.1.3${nl}deploy at 0.1.3"
begin "an explicit identity still requires notarization"
publish --identity AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
steps "package --identity AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA --notarize rolltop at 0.1.3${nl}deploy at 0.1.3"
begin "local-only options cannot publish"
ROLLTOP_WITHOUT_DOWNLOAD=1 publish_fails
ROLLTOP_UNSIGNED_UPDATE=1 publish_fails
steps ""
unchanged

begin "notarization uses the local profile"
publish --notarize "My Profile"
steps "package --notarize My Profile at 0.1.3${nl}deploy at 0.1.3"

begin "a higher published version"
echo 200 > "$FAKE/status"
echo 0.1.9 > "$FAKE/published"
publish
committed 0.1.10

begin "a higher tag"
git tag v0.3.4 && git tag v0.9.0-test
publish
committed 0.3.5

for status in 000 500; do
  begin "a feed that can't be read, with the status $status"
  echo "$status" > "$FAKE/status"
  for version in "" 0.2.0; do
    publish_fails ${version:+"$version"}
    said "so the published version isn't known"
  done
  steps ""
  unchanged
done

begin "a feed without a version"
echo 200 > "$FAKE/status"
publish_fails
steps ""
unchanged

begin "a named version"
publish 0.2.0
steps "package --notarize rolltop at 0.2.0${nl}deploy at 0.2.0"
committed 0.2.0

begin "a named version that isn't higher"
echo 200 > "$FAKE/status"
echo 0.2.0 > "$FAKE/published"
for version in 0.1.3 0.2.0; do
  publish_fails "$version"
  said "$version isn't higher than 0.2.0"
done
for version in 0.3 v0.3.0; do
  publish_fails "$version"
  said "isn't a version"
done
steps ""
unchanged

begin "a failed package"
echo fail > "$FAKE/package"
publish_fails
said "Nothing was deployed"
steps "package --notarize rolltop at 0.1.3"
unchanged

begin "a failed deploy"
echo fail > "$FAKE/deploy"
publish_fails
said "may have gone through"
unchanged
# It did go through, and the next one works.
echo 200 > "$FAKE/status"
echo 0.1.3 > "$FAKE/published"
rm "$FAKE/deploy"
publish
committed 0.1.4

begin "a version that can't be raised"
printf '#!/usr/bin/env bash\necho broken > core/Cargo.toml\nexit 1\n' > scripts/set-version.sh
publish_fails
steps ""
unchanged " M scripts/set-version.sh"

begin "a dry run"
publish --dry-run
said "dry run"
steps "package at 0.1.3${nl}deploy --dry-run at 0.1.3"
unchanged
echo fail > "$FAKE/deploy"
publish_fails 0.2.0 --dry-run
said "Nothing was deployed"
unchanged

begin "options that keep the deploy from uploading the new app"
for option in --prebuilt --version --dry-run=true; do publish_fails "$option"; done
publish --help
said "Usage: bun run publish"
ROLLTOP_SAME_VERSION=1 publish_fails
said "scripts/package-app.sh"
steps ""
unchanged

begin "changes that aren't committed"
echo "# mine" >> core/rolltop-a/Cargo.toml
publish_fails
said "core/rolltop-a/Cargo.toml"
unchanged " M core/rolltop-a/Cargo.toml"
git add core
publish_fails
steps ""
unchanged "M  core/rolltop-a/Cargo.toml"

begin "a lock file with changes that aren't committed"
echo "# mine" >> server/Cargo.lock
publish_fails
said "server/Cargo.lock"
steps ""
unchanged " M server/Cargo.lock"

begin "no branch"
git checkout --quiet --detach
publish_fails
said "no branch"
git checkout --quiet main

begin "a commit that fails after the deploy"
printf '#!/bin/sh\nexit 1\n' > .git/hooks/pre-commit
chmod +x .git/hooks/pre-commit
publish_fails
said "git commit -m 'Release 0.1.3' -- core/Cargo.toml core/Cargo.lock server/Cargo.lock"
equal "$what: the changes" "$(git status --porcelain)" " M core/Cargo.lock${nl} M core/Cargo.toml${nl} M server/Cargo.lock"
equal "$what: the version" "$(scripts/app-version.sh)" 0.1.3
rm .git/hooks/pre-commit

contains "the command" "$(cat "$root/package.json")" '"publish": "scripts/publish.sh"'

echo "ok      publishing by hand"
