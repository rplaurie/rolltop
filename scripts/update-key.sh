#!/usr/bin/env bash
# Prints the public key that the app checks its updates with, from
# app/Resources/update-key.txt. Prints nothing while there is no such file: the app is then
# built without updating. README.md, "Updates", says how to make the key.
set -euo pipefail

file="$(cd "$(dirname "$0")/.." && pwd)/app/Resources/update-key.txt"
[[ -f "$file" ]] || exit 0

key="$(tr -d '[:space:]' < "$file")"
# 32 bytes in Base64.
if [[ ! "$key" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
  echo "error: app/Resources/update-key.txt doesn't hold a public key for updates." >&2
  exit 1
fi
echo "$key"
