#!/usr/bin/env bash
# Tests scripts/publish.sh in a temporary repository. Stand-ins take the places of curl, bun
# and scripts/package-app.sh, so nothing is downloaded, packaged or deployed. The version is
# raised for real, by scripts/set-version.sh and Cargo.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-test-publish.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
unset ROLLTOP_SAME_VERSION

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
printf '#!/usr/bin/env bash\nexec fake-step package\n' > scripts/package-app.sh
mkdir -p core/rolltop-a/src core/rolltop-b/src server/src
touch core/rolltop-a/src/lib.rs core/rolltop-b/src/lib.rs server/src/lib.rs
cat > core/Cargo.toml <<'TOML'
[workspace]
resolver = "3"
members = ["rolltop-a", "rolltop-b"]

[workspace.package]
version = "0.1.2"
TOML
printf '[package]\nname = "rolltop-a"\nversion.workspace = true\n' > core/rolltop-a/Cargo.toml
printf '[package]\nname = "rolltop-b"\nversion.workspace = true\n\n[dependencies]\nrolltop-a = { version = "0.1.2", path = "../rolltop-a" }\n' > core/rolltop-b/Cargo.toml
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
    "core/Cargo.lock core/Cargo.toml core/rolltop-b/Cargo.toml server/Cargo.lock "
  equal "$what: the version" "$(scripts/app-version.sh)" "$1"
  equal "$what: the tags" "$(git tag --points-at HEAD)" ""
}
nl=$'\n'

begin "a success"
echo "more" >> notes.txt
echo "new" > staged.txt
git add staged.txt
publish --secrets-file "a file"
steps "package at 0.1.3${nl}deploy --secrets-file a file at 0.1.3"
committed 0.1.3
equal "$what: other changes stay" "$(git status --porcelain)" " M notes.txt${nl}A  staged.txt"
publish
committed 0.1.4

begin "a higher published version"
echo 200 > "$FAKE/status"
echo 0.1.9 > "$FAKE/published"
publish
committed 0.1.10

begin "a higher tag"
git tag v0.3.4 && git tag v0.9.0-test
publish
committed 0.3.5

begin "a feed that can't be read"
echo 500 > "$FAKE/status"
publish
said "couldn't read"
committed 0.1.3

begin "a feed without a version"
echo 200 > "$FAKE/status"
publish_fails
steps ""
unchanged

begin "a named version"
publish 0.2.0
steps "package at 0.2.0${nl}deploy at 0.2.0"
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
steps "package at 0.1.3"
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
steps "package at 0.1.3"
unchanged

begin "a deploy that ends well in spite of an interruption"
echo finish > "$FAKE/deploy"
interrupt
equal "$what: the status" "$status" 0
committed 0.1.3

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

begin "no branch"
git checkout --quiet --detach
publish_fails
said "no branch"
git checkout --quiet main

begin "a commit that fails after the deploy"
printf '#!/bin/sh\nexit 1\n' > .git/hooks/pre-commit
chmod +x .git/hooks/pre-commit
publish_fails
said "git commit -m 'Release 0.1.3' -- core/Cargo.toml"
equal "$what: the version" "$(scripts/app-version.sh)" 0.1.3
rm .git/hooks/pre-commit

contains "the command" "$(cat "$root/package.json")" '"publish": "scripts/publish.sh"'

echo "ok      publishing by hand"
