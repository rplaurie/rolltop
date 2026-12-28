#!/usr/bin/env bash
# Builds the Rust static library (core/target/release/librolltop_ffi.a) and
# generates the Swift bindings into app/Sources. Run before `swift build`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
core="$root/core"
app_sources="$root/app/Sources"

# uniffi-bindgen reads `cargo metadata` from the working directory.
cd "$core"
cargo build --release -p rolltop-ffi

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
cargo run --quiet -p uniffi-bindgen -- \
  generate --library target/release/librolltop_ffi.a \
  --language swift --out-dir "$out"

# Copy only when changed, so SwiftPM doesn't rebuild on every run.
install_if_changed() {
  mkdir -p "$(dirname "$2")"
  if ! cmp -s "$1" "$2"; then cp "$1" "$2"; fi
}
install_if_changed "$out/RolltopCoreFFI.h" "$app_sources/RolltopCoreFFI/RolltopCoreFFI.h"
install_if_changed "$out/RolltopCore.swift" "$app_sources/RolltopCore/RolltopCore.generated.swift"
