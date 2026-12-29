#!/usr/bin/env bash
# Builds the app and packages that one build twice, for scripts/build-site.sh:
# build/Rolltop-<version>.dmg, which people download, and build/Rolltop-<version>.zip, with
# which installed apps update themselves.
#
# If there is a public key for updates, this also writes build/appcast.xml, the feed that
# offers the zip to installed apps. That takes the private key, in the login keychain. With
# ROLLTOP_UNSIGNED_UPDATE=1 it doesn't, and leaves the feed to scripts/sign-update.sh.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

# The page says "Apple silicon", and bundle-app.sh builds for this Mac's processor.
if [[ "$(uname -m)" != arm64 ]]; then
  echo "Run this on a Mac with Apple silicon. This one is $(uname -m)." >&2
  exit 1
fi

scripts/bundle-app.sh

version="$(scripts/app-version.sh)"
zip="build/Rolltop-$version.zip"
dmg="build/Rolltop-$version.dmg"
feed="build/appcast.xml"
update_key="$(scripts/update-key.sh)"
sign="${update_key:+1}"
[[ "${ROLLTOP_UNSIGNED_UPDATE:-}" != 1 ]] || sign=""
if [[ -n "$sign" ]]; then
  feed_url="$(plutil -extract SUFeedURL raw build/Rolltop.app/Contents/Info.plist)"
  scripts/check-version.sh "$version" "$feed_url"
fi
rm -f build/Rolltop-*.zip build/Rolltop-*.dmg "$feed"
if [[ -n "$sign" ]]; then
  scripts/make-update.sh build/Rolltop.app "$zip" "$feed"
else
  ditto -c -k --sequesterRsrc --keepParent build/Rolltop.app "$zip"
  [[ -n "$update_key" ]] || echo "There is no app/Resources/update-key.txt, so this version can't update itself."
fi

scripts/make-dmg.sh build/Rolltop.app "$dmg"

echo "Packaged $root/$dmg and $zip"
