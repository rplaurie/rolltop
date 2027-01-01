#!/usr/bin/env bash
# Tests scripts/build-site.sh, which puts the app on the download page, and scripts/deploy.sh, in
# a temporary repository. Both run on Linux, in the release workflow, and on the Macs of those who
# deploy by hand. Stand-ins take the places of `uname`, Apple's tools and the deploy.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-test-site.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
unset ROLLTOP_VERIFIED ROLLTOP_WITHOUT_DOWNLOAD

fail() { echo "FAILED  $*" >&2; exit 1; }
equal() { [[ "$2" == "$3" ]] || fail "$1: expected \"$3\", got \"$2\""; }
contains() { [[ "$2" == *"$3"* ]] || fail "$1: \"$3\" isn't in \"$2\""; }
# Runs a command that has to fail, and prints what it says.
fails() { if "$@" 2>&1; then fail "$* succeeded"; fi; }

mkdir "$temp/bin" "$temp/repository"
printf '#!/bin/sh\necho "${FAKE_SYSTEM:?}"\n' > "$temp/bin/uname"
chmod +x "$temp/bin/uname"
export PATH="$temp/bin:$PATH" DEPLOYS="$temp/deploys" VERIFICATIONS="$temp/verifications"

cd "$temp/repository"
git init --quiet --initial-branch=main
mkdir -p core app/Resources build server/public
cp -R "$root/scripts" .
# scripts/test-signing.sh tests the real one. Here it only matters who calls it, for which files.
cat > scripts/verify-downloads.sh <<'VERIFY'
#!/usr/bin/env bash
set -euo pipefail
echo verified >> "$VERIFICATIONS"
[[ $# == 2 && -f "$2/Rolltop-$1.dmg" && -f "$2/Rolltop-$1.zip" ]]
if [[ -n "${REJECT_DOWNLOADS:-}" ]]; then
  echo "invalid downloads" >&2
  exit 1
fi
VERIFY
version=0.2.0
printf 'version = "%s"\n' "$version" > core/Cargo.toml
cp "$root/app/Resources/AppIcon.icns" app/Resources/
cp "$root/server/index.template.html" server/
git add -A
git commit --quiet -m "Start"

# First on a Mac, which asks Apple's tools. There is no key for updates here, so no feed is needed.
export FAKE_SYSTEM=Darwin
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
: > "$VERIFICATIONS"
scripts/build-site.sh
equal "a Mac verifies the downloads itself" "$(cat "$VERIFICATIONS")" verified
equal "the files for download" "$(cd server/public/download && echo *)" "Rolltop-$version.dmg Rolltop-$version.zip"
contains "the link on the page" "$(cat server/public/index.html)" "href=\"/download/Rolltop-$version.dmg\""

# A line for these files, as Linux needs it, doesn't keep a Mac from asking.
downloads=("Rolltop-$version.dmg" "Rolltop-$version.zip")
verified="$(scripts/hash-files.sh "$version" build "${downloads[@]}")"
ROLLTOP_VERIFIED="$verified" REJECT_DOWNLOADS=1 fails scripts/build-site.sh >/dev/null
[[ ! -e server/public/download ]] || fail "a Mac took another's word for the downloads"

# Linux takes only the files that a Mac has verified, for this commit and version.
export FAKE_SYSTEM=Linux
: > "$VERIFICATIONS"
contains "downloads that no Mac has verified" "$(fails scripts/build-site.sh)" "none has verified these"
export ROLLTOP_VERIFIED="$verified"
scripts/build-site.sh
equal "the verified files for download" "$(cd server/public/download && echo *)" "${downloads[*]}"
for file in "${downloads[@]}"; do
  cp "build/$file" "$temp/kept"
  echo "changed" >> "build/$file"
  # Even if the checksum beside it fits.
  (cd build && shasum -a 256 "$file" > "$file.sha256")
  contains "a changed $file" "$(fails scripts/build-site.sh)" "aren't the files that were checked"
  [[ ! -e server/public/download ]] || fail "staged a changed $file"
  rm "build/$file"
  contains "a missing $file" "$(fails scripts/build-site.sh)" "$file is missing"
  cp "$temp/kept" "build/$file"
done
ROLLTOP_VERIFIED="${verified/ $version / 0.1.9 }" fails scripts/build-site.sh >/dev/null
ROLLTOP_VERIFIED="${verified% *}" fails scripts/build-site.sh >/dev/null
git commit --quiet --allow-empty -m "Another commit"
contains "files that were verified for another commit" "$(fails scripts/build-site.sh)" "aren't the files that were checked"
ROLLTOP_VERIFIED="$(scripts/hash-files.sh "$version" build "${downloads[@]}")"

# With a key for updates, the feed also has to fit the verified zip.
sign_feed() { bun "$root/scripts/sign-test-feed.ts" "$temp/$1.key" "$temp/$1.txt" "$version" "build/Rolltop-$version.zip" build/appcast.xml; }
sign_feed other
sign_feed right
cp "$temp/right.txt" app/Resources/update-key.txt
scripts/build-site.sh
cmp build/appcast.xml server/public/download/appcast.xml || fail "the feed isn't there for download"
sed 's/length="/length="1/' build/appcast.xml > "$temp/feed" && mv "$temp/feed" build/appcast.xml
contains "a changed feed" "$(fails scripts/build-site.sh)" "was changed after signing"
sign_feed other
contains "a feed with another key" "$(fails scripts/build-site.sh)" "signed with another key"
rm build/appcast.xml
contains "no feed" "$(fails scripts/build-site.sh)" "appcast.xml is missing"
[[ ! -e server/public/download ]] || fail "staged downloads with a bad feed"
[[ ! -s "$VERIFICATIONS" ]] || fail "Linux ran the verifier"

# A local deploy must run the build hook, even with old build output on disk. It never passes on
# ROLLTOP_VERIFIED, which is still set here.
cat > "$temp/bin/bun" <<'BUN'
#!/usr/bin/env bash
echo "$*${ROLLTOP_VERIFIED:+ with ROLLTOP_VERIFIED}" >> "$DEPLOYS"
BUN
chmod +x "$temp/bin/bun"
fails scripts/deploy.sh --prebuilt >/dev/null
fails scripts/deploy.sh --prebuilt=true >/dev/null
fails scripts/deploy.sh public >/dev/null
ROLLTOP_WITHOUT_DOWNLOAD=1 fails scripts/deploy.sh >/dev/null
[[ ! -e "$DEPLOYS" ]] || fail "bypassed the download check"
scripts/deploy.sh
scripts/deploy.sh --secrets-file "a file"
ROLLTOP_WITHOUT_DOWNLOAD=1 scripts/deploy.sh --dry-run
equal "local deploys" "$(cat "$DEPLOYS")" "run --cwd server cf deploy --no-provision
run --cwd server cf deploy --no-provision --secrets-file a file
run --cwd server cf deploy --no-provision --dry-run"


echo "ok      the download page and deploys by hand"
