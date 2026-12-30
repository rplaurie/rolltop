#!/usr/bin/env bash
# Usage: scripts/package-app.sh [--sign | --identity FINGERPRINT] [--notarize PROFILE]
# The signing runner uses --from-ci for the ZIP from the build job. It never compiles.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
source scripts/signing.sh

[[ "$(uname -m)" == arm64 ]] || signing_error "Run this on a Mac with Apple silicon."
identity=- profile="" ci=""
while (($#)); do
  case "$1" in
    --sign) [[ "$identity" != - ]] || identity=auto ;;
    --identity) [[ -n "${2:-}" && "$2" =~ ^[0-9a-fA-F]{40}$ ]] || signing_error "Expected --identity FINGERPRINT."
      identity="$2"; shift ;;
    --notarize) [[ -n "${2:-}" && "$2" != -* ]] || signing_error "Expected --notarize PROFILE."
      profile="$2"; shift ;;
    --from-ci) ci=1 ;;
    *) signing_error "Unknown packaging option $1." ;;
  esac
  shift
done

app=build/Rolltop.app
version="$(scripts/app-version.sh)"
if [[ -n "$ci" ]]; then
  version="${VERSION:?Missing build version}"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || signing_error "Invalid build version."
  : "${ROLLTOP_KEYCHAIN:?Missing CI keychain}" "${NOTARY_KEY:?Missing API key}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER:?}"
  auth=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
  identity="$(developer_identity "")"
  ditto -x -k build/compiled.zip build
  [[ "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" == "$version" ]] || signing_error "Wrong app version."
  sign_sparkle "$app" "$identity"
  sign_code "$identity" "$app"
  verify_app "$app"
else
  if [[ -n "$profile" ]]; then
    auth=(--keychain-profile "$profile")
    [[ "$identity" != - ]] || identity=auto
  fi
  if [[ "$identity" == - ]]; then
    scripts/bundle-app.sh
  else
    identity="$(developer_identity "${identity#auto}")"
    scripts/bundle-app.sh --identity "$identity"
  fi
fi

temp="$(mktemp -d "$root/build/.package.XXXXXX")"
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

update_key="$(scripts/update-key.sh)"
sign="${update_key:+1}"
if [[ -n "$ci" || "${ROLLTOP_UNSIGNED_UPDATE:-}" == 1 ]]; then sign=""; fi
if [[ -n "$sign" ]]; then
  feed_url="$(plutil -extract SUFeedURL raw "$app/Contents/Info.plist")"
  scripts/check-version.sh "$version" "$feed_url"
fi

notarize() {
  local submission="$1" target="$2"
  xcrun notarytool submit "$submission" --wait --output-format json "${auth[@]}" > "$temp/result.json"
  if [[ "$(plutil -extract status raw "$temp/result.json")" != Accepted ]]; then
    signing_error "Apple did not accept $submission. See notarytool log for submission $(plutil -extract id raw "$temp/result.json")."
  fi
  xcrun stapler staple "$target"
  xcrun stapler validate "$target"
}

check_copy() {
  verify_app "$1"
  if [[ -n "$profile$ci" ]]; then
    xcrun stapler validate "$1"
    spctl --assess --type execute --verbose=2 "$1"
  fi
}

if [[ -n "$profile$ci" ]]; then
  ditto -c -k --sequesterRsrc --keepParent "$app" "$temp/submission.zip"
  notarize "$temp/submission.zip" "$app"
fi

# Both final artifacts come from the same app, including its ticket.
zip="$temp/Rolltop-$version.zip"
dmg="$temp/Rolltop-$version.dmg"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
scripts/make-dmg.sh "$app" "$dmg"
if [[ "$identity" != - ]]; then
  codesign --force --sign "$identity" --timestamp "$dmg"
  if [[ -n "$profile$ci" ]]; then notarize "$dmg" "$dmg"; fi
  codesign --verify --strict "$dmg"
  verify_signature "$dmg"
  if [[ -n "$profile$ci" ]]; then
    spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
  fi
  ditto -x -k "$zip" "$temp/update"
  check_copy "$temp/update/Rolltop.app"
  mkdir "$volume"
  hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$volume" "$dmg"
  mounted=1
  check_copy "$volume/Rolltop.app"
  hdiutil detach -quiet "$volume"
  mounted=""
fi

if [[ -n "$sign" ]]; then
  scripts/sign-update.sh "$zip" "$temp/appcast.xml" app/Resources/release-notes.md
fi
rm -f build/Rolltop-*.zip build/Rolltop-*.dmg build/appcast.xml
mv "$dmg" "$zip" build/
if [[ -n "$sign" ]]; then mv "$temp/appcast.xml" build/; fi
echo "Packaged $root/build/Rolltop-$version.dmg and .zip"
