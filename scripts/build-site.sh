#!/usr/bin/env bash
# Adds the generated files to server/public, the folder the Worker serves: the
# download page with the app's version and a link to the source code, its icons, the disk
# image that the page links to, and the zip and the feed for updates. `cf` runs this before
# every dev, build and deploy.
#
# Fails if build/Rolltop-<version>.dmg or .zip is missing, so a deploy can't publish a dead
# download link. If there is a public key for updates, it also fails if installed apps
# wouldn't accept build/appcast.xml and the zip. It always checks that Apple has accepted both
# downloads: scripts/check-downloads.sh says how, on a Mac and on Linux. For local runs and tests,
# ROLLTOP_WITHOUT_DOWNLOAD=1 omits the downloads even if local builds exist.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

version="$(scripts/app-version.sh)"
dmg="build/Rolltop-$version.dmg"
zip="build/Rolltop-$version.zip"
feed="build/appcast.xml"
update_key="$(scripts/update-key.sh)"
public="server/public"

missing=()
[[ -f "$dmg" ]] || missing+=("$dmg is missing, so the page's download link would be dead.")
[[ -f "$zip" ]] || missing+=("$zip is missing, so installed apps couldn't update themselves.")
[[ -z "$update_key" || -f "$feed" ]] || missing+=("$feed is missing, so installed apps would find no updates.")

rm -rf "$public/download"
if [[ "${ROLLTOP_WITHOUT_DOWNLOAD:-}" == 1 ]]; then
  echo "Skipping downloads for local development." >&2
elif ((${#missing[@]} == 0)); then
  # Check the exact files that will go live. Another packaging run can
  # replace the originals in build/ while the checks are running.
  staging="$(mktemp -d "$root/server/.download.XXXXXX")"
  trap 'rm -rf "$staging"' EXIT
  cp "$dmg" "$zip" "$staging/"
  scripts/check-downloads.sh "$version" "$staging"
  if [[ -n "$update_key" ]]; then
    cp "$feed" "$staging/"
    scripts/check-update.ts "$update_key" "$version" "$staging/${zip##*/}" "$staging/appcast.xml"
  fi
  mv "$staging" "$public/download"
  trap - EXIT
else
  printf 'error: %s\n' "${missing[@]}" >&2
  echo "To package and deploy a new version, use: bun run publish" >&2
  echo "To only package $version, use: scripts/package-app.sh --notarize rolltop" >&2
  echo "If $version is published already, put ROLLTOP_SAME_VERSION=1 before that." >&2
  echo "To run the Worker locally without the download, set ROLLTOP_WITHOUT_DOWNLOAD=1." >&2
  exit 1
fi

source_url="$(scripts/source-url.sh)"
source_link="${source_url:+ <a href=\"$source_url\">Source code</a>}"
sed -e "s/{{version}}/$version/g" -e "s|{{source}}|$source_link|" server/index.template.html > "$public/index.html"
# The app's icon is a list of PNG files in these and other sizes. Each has its type and length
# before it, and its width at byte 16. Without macOS's `sips`, so that Linux can build this too.
for size in 64 256 512; do
  size="$size" perl -0777 -ne '
    for (my $at = 8; $at + 32 <= length; ) {
      my ($length, $start, $width) = unpack "x$at x4 N a4 x12 N", $_;
      if ($start eq "\x89PNG" && $width == $ENV{size}) { print substr $_, $at + 8, $length - 8; exit }
      last if $length < 8;
      $at += $length;
    }
    die "error: app/Resources/AppIcon.icns has no picture of $ENV{size} pixels.\n";
  ' app/Resources/AppIcon.icns > "$public/icon-$size.png"
done
