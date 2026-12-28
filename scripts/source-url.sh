#!/usr/bin/env bash
# Prints the public address of the source code, `repository` in core/Cargo.toml.
# Prints nothing while that isn't set; the app and the download page then have no link.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
sed -n 's/^repository = "\(.*\)"/\1/p' "$root/core/Cargo.toml" | head -n 1
