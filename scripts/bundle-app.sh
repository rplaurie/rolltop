#!/usr/bin/env bash
# Builds the app in release mode and wraps it in build/Rolltop.app.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

scripts/build-core.sh
swift build --disable-keychain --package-path app -c release --product Rolltop
bin_dir="$(swift build --disable-keychain --package-path app -c release --show-bin-path)"

app="build/Rolltop.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/Rolltop" "$app/Contents/MacOS/Rolltop"
# SwiftPM resource bundles. EditorResources looks for them in Contents/Resources.
cp -R "$bin_dir"/*.bundle "$app/Contents/Resources/"
cp app/Resources/AppIcon.icns "$app/Contents/Resources/"
# The About panel links to these.
cp LICENSE "$app/Contents/Resources/Licence.txt"
cp licences/app.txt "$app/Contents/Resources/Third-Party Licences.txt"

version="$(scripts/app-version.sh)"
update_key="$(scripts/update-key.sh)"
source_url="$(scripts/source-url.sh)"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Rolltop</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.rolltop.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Rolltop</string>
    <key>CFBundleDisplayName</key>
    <string>Rolltop</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$version</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Rolltop contributors</string>
</dict>
</plist>
PLIST
if [[ -n "$source_url" ]]; then
  plutil -insert RolltopSourceURL -string "$source_url" "$app/Contents/Info.plist"
fi

# The Worker serves the feed beside the download; see scripts/build-site.sh.
scripts/embed-sparkle.sh "$app" "$bin_dir" https://rolltop.infopanel.org/download/appcast.xml "$update_key"

# Ad-hoc signature so the bundle's seal matches its contents. Not a Developer ID
# signature; notarization comes later.
codesign --force --sign - "$app"

echo "Built $root/$app"
