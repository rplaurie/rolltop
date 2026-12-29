#!/usr/bin/env bash
# Usage: scripts/embed-sparkle.sh <app> <folder with Sparkle.framework> <feed address> <public key>
#
# Puts Sparkle, which installs updates, in an app bundle and signs it. Sign the app itself
# after this. With an empty public key the app gets no settings for updates, and never
# starts Sparkle. The framework is there anyway, because the app is linked to it.
set -euo pipefail

app="$1"
framework="$app/Contents/Frameworks/Sparkle.framework"
feed_url="$3"
public_key="$4"

mkdir -p "$app/Contents/Frameworks"
rm -rf "$framework"
ditto "$2/Sparkle.framework" "$framework"
# The services are only for sandboxed apps, and the rest is only for compiling.
for unused in XPCServices Headers PrivateHeaders Modules; do
  rm -rf "${framework:?}/$unused" "$framework/Versions/B/$unused"
done

# From the inside out, as Sparkle's documentation says, and never with --deep.
#
# Ad hoc, so the app itself can't have the hardened runtime (`-o runtime`) yet: it would then
# refuse to load a framework that isn't signed by the same team. With a Developer ID, use
# that identity here and for the app, and give the app the hardened runtime too.
for part in "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework"; do
  codesign --force --sign - --options runtime "$part"
done

[[ -n "$public_key" ]] || exit 0
set_key() { plutil -replace "$@" "$app/Contents/Info.plist"; }
set_key SUFeedURL -string "$feed_url"
set_key SUPublicEDKey -string "$public_key"
# Check the signatures of the feed and of the update before reading either.
set_key SUVerifyUpdateBeforeExtraction -bool YES
set_key SURequireSignedFeed -bool YES
set_key SURequireFeedBundleIdentifier -bool YES
# Only an app may be an update, not an installer package.
set_key SUAllowsPackageUpdates -bool NO
set_key SUEnableSystemProfiling -bool NO
# The user installs each update. Until there is a Developer ID, macOS asks for the login
# password after one, and that shouldn't come out of nowhere.
set_key SUAllowsAutomaticUpdates -bool NO
# SUEnableAutomaticChecks isn't set, so Sparkle asks the user whether it may look for
# updates by itself, at the second launch.
