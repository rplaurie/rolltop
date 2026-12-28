#!/usr/bin/env bash
# Prints the app's version, from core/Cargo.toml.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
sed -n 's/^version = "\(.*\)"/\1/p' "$root/core/Cargo.toml" | head -n 1
