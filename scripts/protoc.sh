#!/usr/bin/env bash
# Runs a pinned protoc, downloading it into core/target on first use. Cargo calls this
# for libsignal's build scripts, through PROTOC in .cargo/config.toml.
set -euo pipefail

version=37.1

root="$(cd "$(dirname "$0")/.." && pwd)"
tools="$root/core/target/tools"
protoc="$tools/protoc-$version/bin/protoc"

if [[ ! -x "$protoc" ]]; then
  case "$(uname -sm)" in
    Darwin\ *)
      platform=osx-universal_binary
      sha256=0dbf9dd5ff09718aff74085866efacea8b9ae96f529f6be077c5b34d339529f1 ;;
    Linux\ aarch64)
      platform=linux-aarch_64
      sha256=9a7af4dd2e1fbfd72d84cf8c98733198d0aae28966871e57dca5e90236cc7462 ;;
    Linux\ x86_64)
      platform=linux-x86_64
      sha256=46f17ec11a31c78aee697c1e588924b8a3c85d72ffbd10690f6b617a331e4bd8 ;;
    *)
      echo "scripts/protoc.sh has no protoc for $(uname -sm). Install protoc and set PROTOC to its path." >&2
      exit 1 ;;
  esac
  mkdir -p "$tools"
  # Two build scripts can get here at once, so each unpacks its own copy and moves it
  # into place whole.
  tmp="$(mktemp -d "$tools/tmp.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  curl --fail --silent --show-error --location --retry 3 --output "$tmp/protoc.zip" \
    "https://github.com/protocolbuffers/protobuf/releases/download/v$version/protoc-$version-$platform.zip" >&2
  echo "$sha256  $tmp/protoc.zip" | shasum -a 256 --check --status || {
    echo "The downloaded protoc $version doesn't match its expected checksum." >&2
    exit 1
  }
  unzip -q "$tmp/protoc.zip" -d "$tmp/protoc-$version"
  # Fails if the other script was first; its copy is the same.
  mv -n "$tmp/protoc-$version" "$tools/" 2>/dev/null || true
  rm -rf "$tmp"
  trap - EXIT
fi

exec "$protoc" "$@"
