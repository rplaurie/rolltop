#!/usr/bin/env bash
# Usage: scripts/verify-downloads.sh <version> <directory>
# Check the actual downloads, including on retries and Worker-only deploys. Only
# package-app.sh uses --signed-only, for local testing without submitting to Apple.
set -euo pipefail
source "$(dirname "$0")/signing.sh"
version="$1"
dmg="$2/Rolltop-$version.dmg"
zip="$2/Rolltop-$version.zip"
notarized=1
case "${3:-}" in
  "") ;;
  --signed-only) notarized="" ;;
  *) signing_error "Unexpected verification option: $3" ;;
esac

verify_copy() {
  local app="$1" plist="$1/Contents/Info.plist"
  [[ -d "$app" && ! -L "$app" ]] || signing_error "Missing Rolltop.app in the download."
  verify_app "$app"
  [[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == com.rolltop.app &&
     "$(plutil -extract CFBundleVersion raw "$plist")" == "$version" ]] ||
    signing_error "Expected Rolltop $version in $app."
  if [[ -n "$notarized" ]]; then
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
  fi
}

codesign --verify --strict "$dmg"
verify_signature "$dmg"
if [[ -n "$notarized" ]]; then
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
fi

temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-verify.XXXXXX")"
volume="$temp/volume"
mounted=""
clean_up() {
  if [[ -n "$mounted" ]] && ! hdiutil detach -quiet "$volume"; then
    echo "Couldn't unmount $volume. Leaving the temporary folder in place." >&2
    return
  fi
  rm -rf "$temp"
}
trap clean_up EXIT
ditto -x -k "$zip" "$temp/update"
verify_copy "$temp/update/Rolltop.app"
mkdir "$volume"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$volume" "$dmg"
mounted=1
verify_copy "$volume/Rolltop.app"
hdiutil detach -quiet "$volume"
mounted=""
