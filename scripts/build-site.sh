#!/usr/bin/env bash
# Adds the generated files to server/public, the folder the Worker serves: the
# download page with the app's version and a link to the source code, its icons, the disk
# image that the page links to, and the zip and the feed for updates. `cf` runs this before
# every dev, build and deploy.
#
# Fails if build/Rolltop-<version>.dmg or .zip is missing, so a deploy can't publish a dead
# download link. If there is a public key for updates, it also fails if installed apps
# wouldn't accept build/appcast.xml and the zip. For local runs and tests,
# ROLLTOP_WITHOUT_DOWNLOAD=1 allows the files to be missing.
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
if ((${#missing[@]} == 0)); then
  mkdir "$public/download"
  if [[ -n "$update_key" ]]; then
    scripts/check-update.ts "$update_key" "$version" "$zip" "$feed"
    cp "$feed" "$public/download/"
  fi
  cp "$dmg" "$zip" "$public/download/"
elif [[ "${ROLLTOP_WITHOUT_DOWNLOAD:-}" == 1 ]]; then
  printf 'warning: %s\n' "${missing[@]}" >&2
else
  printf 'error: %s\n' "${missing[@]}" >&2
  echo "To package and deploy a new version, use: bun run publish" >&2
  echo "To only package $version, use: scripts/package-app.sh" >&2
  echo "If $version is published already, put ROLLTOP_SAME_VERSION=1 before that." >&2
  echo "To run the Worker locally without the download, set ROLLTOP_WITHOUT_DOWNLOAD=1." >&2
  exit 1
fi

source_url="$(scripts/source-url.sh)"
source_link="${source_url:+ <a href=\"$source_url\">Source code</a>}"
sed -e "s/{{version}}/$version/g" -e "s|{{source}}|$source_link|" server/index.template.html > "$public/index.html"
for size in 64 256 512; do
  sips -s format png -z "$size" "$size" app/Resources/AppIcon.icns --out "$public/icon-$size.png" >/dev/null
done
