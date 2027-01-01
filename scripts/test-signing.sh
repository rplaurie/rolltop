#!/usr/bin/env bash
# Exercise the release order and failures without any real credentials or Apple services.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-sign-test.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
mkdir "$temp"/{bin,build,scripts,core}
cp scripts/{package-app,signing,app-version,sign-release,verify-downloads}.sh "$temp/scripts/"
cd "$temp"
export PATH="$temp/bin:$PATH" LOG="$temp/log" IDS="$temp/identities"
fail() { echo "FAILED  $*" >&2; exit 1; }
reject() { if ( "$@" ) > "$temp/out" 2>&1; then fail "accepted $*"; fi; }

cat > bin/security <<'SH'
#!/bin/bash
[[ "$*" == "find-identity -v -p codesigning" ]] || exit 1
cat "$IDS"
SH
cat > bin/codesign <<'SH'
#!/bin/bash
set -eu
case "$1" in
  --force)
    [[ "$*" != *--deep* && "$*" == *"--sign $CHOICE "* && "$*" == *" --timestamp "* ]] || exit 1
    [[ "$*" == *.dmg || "$*" == *"--options runtime"* ]] || exit 1
    echo "sign $(basename "${!#}")" >> "$LOG" ;;
  --verify)
    [[ "${!#}" != *"${UNSIGNED:-none}"* ]] || exit 1
    echo "verify $(basename "${!#}")" >> "$LOG" ;;
  --display)
    if [[ "$2" == --extract-certificates=* ]]; then echo "${CHAIN:-G2}" > "${2#*=}1"; exit; fi
    echo 'CodeDirectory v=20500 flags=0x10000(runtime)'
    echo 'Authority=Developer ID Application: Test (43JD98Y785)'
    echo "TeamIdentifier=${TEAM:-43JD98Y785}"
    echo 'Timestamp=Today' ;;
  *) exit 1 ;;
esac
SH
cat > bin/xcrun <<'SH'
#!/bin/bash
set -eu
echo "$1 $2 $(basename "$3")" >> "$LOG"
if [[ "$1" == notarytool ]]; then
  [[ "$*" == *"--wait --output-format json --keychain-profile Test Profile" ]] || exit 1
  status=Accepted
  if [[ "$3" == *${REJECT:-none} ]]; then status=Invalid; fi
  echo "{\"status\":\"$status\",\"id\":\"test\"}"
elif [[ "$2" == staple ]]; then
  if [[ -d "$3" ]]; then touch "$3/ticket"; else echo ticket >> "$3"; fi
elif [[ "$2" == validate ]]; then
  [[ "$3" != *"${UNTICKETED:-none}"* ]] || exit 1
  if [[ -d "$3" ]]; then [[ -f "$3/ticket" ]]; else grep -q ticket "$3"; fi
fi
SH
cat > bin/spctl <<'SH'
#!/bin/bash
echo "assess $(basename "${!#}")" >> "$LOG"
[[ -z "${DENIED:-}" ]]
SH
cat > bin/hdiutil <<'SH'
#!/bin/bash
if [[ "$1" == attach ]]; then
  while [[ "$1" != -mountpoint ]]; do shift; done
  cp -R build/Rolltop.app "$2/"
fi
SH
cat > scripts/bundle-app.sh <<'SH'
#!/bin/bash
set -eu
source scripts/signing.sh
[[ "$1" == --identity && "$2" == "$CHOICE" ]]
mkdir -p build/Rolltop.app/Contents
echo '{"CFBundleIdentifier":"com.rolltop.app","CFBundleVersion":"1.2.3"}' > build/Rolltop.app/Contents/Info.plist
rm -f build/Rolltop.app/ticket
sign_sparkle build/Rolltop.app "$2"
sign_code "$2" build/Rolltop.app
SH
cat > scripts/make-dmg.sh <<'SH'
#!/bin/bash
[[ -f "$1/ticket" ]] || exit 1
echo image > "$2"
SH
cat > scripts/sign-update.sh <<'SH'
#!/bin/bash
[[ -f build/Rolltop.app/ticket ]] || exit 1
echo sparkle >> "$LOG"
touch "$2"
SH
printf '#!/bin/bash\necho key\n' > scripts/update-key.sh
printf '#!/bin/bash\nexit 0\n' > scripts/check-version.sh
# Only the feed address is a stand-in. Read the actual JSON with plutil.
cat > bin/plutil <<'SH'
#!/bin/bash
if [[ "$2" == SUFeedURL ]]; then echo feed; else exec /usr/bin/plutil "$@"; fi
SH
chmod +x bin/* scripts/*.sh
echo 'version = "1.2.3"' > core/Cargo.toml
export CHOICE=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
other=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
source scripts/signing.sh
echo " 1) $CHOICE \"Developer ID Application: Test (OTHERTEAM)\"" > "$IDS"
reject developer_identity ""
echo " 2) $other \"Developer ID Application: Test (43JD98Y785)\"" >> "$IDS"
[[ "$(developer_identity "")" == "$other" ]] || fail "wrong identity"
reject developer_identity "$CHOICE"
echo " 3) $CHOICE \"Developer ID Application: Test (43JD98Y785)\"" >> "$IDS"
reject developer_identity ""
reject developer_identity "not-a-fingerprint"
[[ "$(developer_identity "$CHOICE")" == "$CHOICE" ]] || fail "explicit fingerprint"

package=(scripts/package-app.sh --identity "$CHOICE" --notarize "Test Profile")
for ext in .zip .dmg; do
  REJECT="$ext" reject "${package[@]}"
  grep -q 'did not accept' "$temp/out" || fail "failed before rejection"
  [[ ! -f build/appcast.xml ]] || fail "published a rejected update"
done
TEAM=OTHER reject "${package[@]}"
DENIED=1 reject "${package[@]}"
: > "$LOG"
"${package[@]}" >/dev/null
cat > "$temp/expected" <<'ORDER'
sign Autoupdate
sign Updater.app
sign Sparkle.framework
sign Rolltop.app
notarytool submit submission.zip
stapler staple Rolltop.app
stapler validate Rolltop.app
sign Rolltop-1.2.3.dmg
notarytool submit Rolltop-1.2.3.dmg
stapler staple Rolltop-1.2.3.dmg
stapler validate Rolltop-1.2.3.dmg
verify Rolltop-1.2.3.dmg
stapler validate Rolltop-1.2.3.dmg
assess Rolltop-1.2.3.dmg
verify Rolltop.app
stapler validate Rolltop.app
assess Rolltop.app
verify Rolltop.app
stapler validate Rolltop.app
assess Rolltop.app
sparkle
ORDER
diff -u "$temp/expected" "$LOG"
unzip -Z1 build/Rolltop-1.2.3.zip | grep -x 'Rolltop.app/ticket' >/dev/null
grep -q ticket build/Rolltop-1.2.3.dmg

# Packaging goes on without an answer from the feed, but not with a version that is too low.
printf '#!/bin/bash\nexit 3\n' > scripts/check-version.sh
"${package[@]}" > "$temp/out" 2>&1 || fail "packaging needs the feed"
grep -q 'warning: nothing checks' "$temp/out" || fail "no warning without the feed"
printf '#!/bin/bash\nexit 1\n' > scripts/check-version.sh
reject "${package[@]}"

# Rechecking the public files must require all three signatures and tickets,
# regardless of the arguments or identity used for local packaging.
verify=(scripts/verify-downloads.sh 1.2.3 build)
for part in .dmg update/Rolltop.app volume/Rolltop.app; do
  UNSIGNED="$part" reject "${verify[@]}"
  UNTICKETED="$part" reject "${verify[@]}"
done
TEAM=OTHER reject "${verify[@]}"
DENIED=1 reject "${verify[@]}"
cp build/Rolltop-1.2.3.dmg build/Rolltop-1.2.4.dmg
cp build/Rolltop-1.2.3.zip build/Rolltop-1.2.4.zip
reject scripts/verify-downloads.sh 1.2.4 build
grep -q 'Expected Rolltop 1.2.4' "$temp/out" || fail "missed mismatched version"

# Exercise the CI wrapper with a fake keychain, pinned certificate and API key. Never
# let this test use the login keychain, even when testing a failure.
export RUNNER_TEMP="$temp/runner" VERSION=1.2.3
mkdir "$RUNNER_TEMP"
export DEVELOPER_ID_P12=aWRlbnRpdHk= P12_PASSWORD=example NOTARY_PRIVATE_KEY=test NOTARY_KEY_ID=id NOTARY_ISSUER=issuer
cat > bin/security <<'SH'
#!/bin/bash
set -eu
[[ "${!#}" == "$RUNNER_TEMP/"* ]]
case "$1" in
  create-keychain) touch "${!#}" ;;
  delete-keychain) echo deleted >> "$LOG" ;;
  import) if [[ "$2" == *.p12 ]]; then [[ "$(cat "$2")" == identity ]]; fi ;;
  find-identity) tail -1 "$IDS" ;;
esac
SH
cat > bin/curl <<'SH'
#!/bin/bash
echo G2 > "${!#}"
SH
cat > bin/shasum <<'SH'
#!/bin/bash
if [[ "$*" == *--check* ]]; then cat >/dev/null; else exec /usr/bin/shasum "$@"; fi
SH
cat > bin/xcrun <<'SH'
#!/bin/bash
set -eu
if [[ "$1" == notarytool ]]; then
  [[ "$*" == *"--key $NOTARY_KEY --key-id id --issuer issuer" && "$(cat "$NOTARY_KEY")" == test ]] || exit 1
  echo '{"status":"Accepted"}'
elif [[ "$2" == staple && -d "$3" ]]; then
  touch "$3/ticket"
fi
SH
chmod +x bin/*
rm -f build/Rolltop.app/ticket
ditto -c -k --keepParent build/Rolltop.app build/compiled.zip
rm -rf build/Rolltop.app
NOTARY_ISSUER="" reject scripts/sign-release.sh
CHAIN=other reject scripts/sign-release.sh
[[ "$(tail -1 "$LOG")" == deleted && -z "$(ls -A "$RUNNER_TEMP")" ]] || fail "cleanup after a signing error"
scripts/sign-release.sh >/dev/null
[[ "$(tail -1 "$LOG")" == deleted && -z "$(ls -A "$RUNNER_TEMP")" ]] || fail "cleanup after signing"
(cd build && /usr/bin/shasum -a 256 --check --status ./*.sha256)
echo "ok      signing and notarization"
