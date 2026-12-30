#!/usr/bin/env bash
# Usage: scripts/embed-sparkle.sh <app> <folder with Sparkle.framework> <feed address> <public key> [identity]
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

# Sign from the inside out. The caller signs the containing app last.
source "$(dirname "$0")/signing.sh"
sign_sparkle "$app" "${5:--}"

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
# Let the user choose when to install, including the transition to Developer ID.
set_key SUAllowsAutomaticUpdates -bool NO
# SUEnableAutomaticChecks isn't set, so Sparkle asks the user whether it may look for
# updates by itself, at the second launch.
