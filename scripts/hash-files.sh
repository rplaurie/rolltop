#!/usr/bin/env bash
# Usage: scripts/hash-files.sh <version> <folder> <file>...
#        scripts/hash-files.sh --check <what it printed> <version> <folder> <file>...
#
# Prints one line with the current commit, the version and the SHA-256 of each file. With
# --check, it fails unless it would print that same line again.
#
# The release workflow passes this line from the job that checked files to the one that uses
# them, as a job output. An artifact, and a checksum in it, could have been replaced since.
set -euo pipefail

expected="" check=""
if [[ "${1:-}" == --check ]]; then
  check=1
  expected="$2"
  shift 2
fi
version="$1"
folder="$2"
shift 2
(($#)) || { echo "error: name the files to hash." >&2; exit 2; }

line="$(git -C "$(dirname "$0")" rev-parse HEAD) $version"
for file in "$@"; do
  [[ -f "$folder/$file" && ! -L "$folder/$file" ]] || { echo "error: $folder/$file is missing." >&2; exit 1; }
  hash="$(shasum -a 256 < "$folder/$file")"
  line+=" $file=${hash%% *}"
done

if [[ -z "$check" ]]; then
  echo "$line"
elif [[ "$line" != "$expected" ]]; then
  printf '%s\n' "error: these aren't the files that were checked." "  expected: ${expected:-nothing was checked}" "  found:    $line" >&2
  exit 1
fi
