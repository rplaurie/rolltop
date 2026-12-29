#!/usr/bin/env bash
# Usage: scripts/make-dmg.sh <app> <dmg>
#
# Makes the disk image that people download: its window shows the app and the Applications
# folder, to drag the one onto the other. It is compressed and read-only. The app in it is an
# exact copy, which this checks at the end; if anything is wrong, no image is written.
#
# It needs no screen, never asks Finder for anything, and mounts the image only in a temporary
# folder. The first run downloads two small Python libraries, which write Finder's layout.
set -euo pipefail

app="${1%/}"
dmg="$2"
root="$(cd "$(dirname "$0")/.." && pwd)"

temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-dmg.XXXXXX")"
volume="$temp/volume"
mounted=""
# Something, such as a virus scanner, may still be reading a new volume.
detach() {
  local try
  for try in 1 2 3 4 5 6 7 8; do
    if hdiutil detach -quiet "$volume"; then
      mounted=""
      return
    fi
    sleep "$try"
  done
  hdiutil detach -force "$volume" >&2 && mounted=""
}
clean_up() {
  # Never deletes what is on a volume that is still there.
  if [[ -n "$mounted" ]] && ! detach; then
    echo "warning: $volume is still mounted." >&2
  else
    rm -rf "$temp"
  fi
}
trap clean_up EXIT
attach() {
  mkdir -p "$volume"
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$volume" "$@"
  mounted=1
}

# From PyPI, pinned. These are the last versions for the Python 3.9 that comes with Apple's
# Command Line Tools and Xcode, so nothing else has to be installed.
tools="$root/core/target/tools"
libraries=()
library() {
  local file="$tools/${1##*/}"
  if [[ ! -f "$file" ]]; then
    mkdir -p "$tools"
    curl --fail --silent --show-error --location --retry 3 --output "$temp/${1##*/}" "https://files.pythonhosted.org/packages/$1"
    mv "$temp/${1##*/}" "$file"
  fi
  echo "$2  $file" | shasum -a 256 --check --status || {
    rm -f "$file"
    echo "error: the downloaded ${1##*/} doesn't match its expected checksum." >&2
    exit 1
  }
  libraries+=("$file")
}
library 47/bf/b1c10362a0d670ee8ae086d92c3ab795fca2a927e4ff25e7cd15224d3863/ds_store-1.3.1-py3-none-any.whl \
  fbacbb0bd5193ab3e66e5a47fff63619f15e374ffbec8ae29744251a6c8f05b5
library 39/a1/4136777ed6a56df83e7c748ad28892f0672cbbcdc3b3d15a57df6ba72443/mac_alias-2.2.2-py3-none-any.whl \
  504ab8ac546f35bbd75ad014d6ad977c426660aa721f2cd3acf3dc2f664141bd
lay_out() { /usr/bin/python3 -I "$root/scripts/lay-out-dmg.py" "${libraries[@]}" "$volume" "$@"; }

name="$(basename "$app")"
size="$(du -sk "$app" | cut -f 1)"
hdiutil create -quiet -size "$((size + size / 10 + 8192))k" -fs HFS+ -volname "${name%.app}" "$temp/new.dmg"
attach "$temp/new.dmg"
ditto "$app" "$volume/$name"
ln -s /Applications "$volume/Applications"
mkdir "$volume/.background"
cp "$root/app/Resources/dmg-background.tiff" "$volume/.background/background.tiff"
lay_out
rm -rf "$volume/.fseventsd" "$volume/.Trashes"
detach

# LZMA, the smallest. macOS has it since 10.15.
hdiutil convert -quiet "$temp/new.dmg" -format ULMO -o "$temp/finished.dmg"
hdiutil verify -quiet "$temp/finished.dmg" || {
  echo "error: the new disk image is damaged." >&2
  exit 1
}

attach -readonly "$temp/finished.dmg"
diff -r --no-dereference "$app" "$volume/$name"
codesign --verify --deep --strict "$volume/$name"
[[ "$(readlink "$volume/Applications")" == /Applications ]]
lay_out --check
detach
mv "$temp/finished.dmg" "$dmg"
