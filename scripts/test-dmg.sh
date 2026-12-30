#!/usr/bin/env bash
# Tests scripts/make-dmg.sh with a small stand-in for Rolltop. Nothing shows a window: the
# images are mounted out of sight, in a temporary folder. It doesn't matter if Rolltop's real
# image is open.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-test-dmg.XXXXXX")"
volume="$temp/volume"
other="$temp/other"
mkdir "$volume" "$other"
clean_up() {
  hdiutil detach -quiet -force "$volume" 2>/dev/null || true
  hdiutil detach -quiet -force "$other" 2>/dev/null || true
  rm -rf "$temp"
}
trap clean_up EXIT

fail() { echo "FAILED  $*" >&2; exit 1; }
equal() { [[ "$2" == "$3" ]] || fail "$1: expected \"$3\", got \"$2\""; }

# With a link inside, as Sparkle.framework has.
app="$temp/Rolltop.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Versions/B"
cp /usr/bin/true "$app/Contents/MacOS/Rolltop"
ln -s B "$app/Contents/Resources/Versions/Current"
head -c 2000000 /dev/urandom > "$app/Contents/Resources/Versions/B/data"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Rolltop</string>
<key>CFBundleIdentifier</key><string>org.rolltop.dmg-test</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$app" 2>/dev/null

dmg="$temp/Rolltop-1.2.3.dmg"
"$root/scripts/make-dmg.sh" "$app" "$dmg"
hdiutil verify -quiet "$dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$volume" "$dmg"
equal "what is on it" "$(cd "$volume" && find . -maxdepth 2 ! -path './Rolltop.app/*' | LC_ALL=C sort | tr '\n' ' ')" \
  ". ./.DS_Store ./.background ./.background/background.tiff ./Applications ./Rolltop.app "
equal "the Applications folder" "$(readlink "$volume/Applications")" /Applications
if touch "$volume/new" 2>/dev/null; then fail "the image can be written to"; fi
diff -r --no-dereference "$app" "$volume/Rolltop.app" || fail "the app was changed"
codesign --verify --deep --strict "$volume/Rolltop.app" || fail "the signature is broken"

# macOS itself has to find the picture by what .DS_Store says, wherever the image is mounted. If
# another version's image is open too, which has the same name, each has to find its own.
"$root/scripts/make-dmg.sh" "$app" "$temp/other.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$other" "$temp/other.dmg"
cat > "$temp/picture.py" <<'PY'
import sys
sys.path[:0] = sys.argv[1:3]
from ds_store import DSStore
with DSStore.open(sys.argv[3], "r") as store:
    records = {entry.code: entry.value for entry in store}
sys.stdout.buffer.write(records[b"icvp"]["backgroundImageAlias"])
PY
cat > "$temp/find.swift" <<'SWIFT'
import Foundation
let alias = try Data(contentsOf: URL(filePath: CommandLine.arguments[1])) as CFData
let bookmark = CFURLCreateBookmarkDataFromAliasRecord(nil, alias)!.takeRetainedValue() as Data
var isStale = false
let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
print(try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &isStale).resolvingSymlinksInPath().path)
SWIFT
swiftc -suppress-warnings -o "$temp/find" "$temp/find.swift"
for image in "$volume" "$other"; do
  /usr/bin/python3 -I "$temp/picture.py" "$root"/core/target/tools/{ds_store,mac_alias}-*.whl "$image/.DS_Store" > "$temp/alias"
  found="$("$temp/find" "$temp/alias")"
  [[ "$found" -ef "$image/.background/background.tiff" ]] || fail "macOS finds \"$found\" instead of the picture in $image"
done
hdiutil detach -quiet "$other"
hdiutil detach -quiet "$volume"

# Nothing is written, and nothing stays mounted, if the app isn't as it was signed.
echo "changed" >> "$app/Contents/Resources/Versions/B/data"
if TMPDIR="$temp" "$root/scripts/make-dmg.sh" "$app" "$temp/bad.dmg" 2>/dev/null; then fail "an app with a broken signature was packaged"; fi
[[ ! -e "$temp/bad.dmg" ]] || fail "an image with a broken app was written"
if ls -d "$temp"/rolltop-dmg.* 2>/dev/null; then fail "a temporary folder is left"; fi

echo "ok      the disk image"
