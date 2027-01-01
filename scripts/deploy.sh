#!/usr/bin/env bash
# Always build the Worker locally so build-site.sh checks the files it will serve.
# A prebuilt Worker or a positional directory of assets would bypass that check.
set -euo pipefail
cd "$(dirname "$0")/.."

dry_run=""
args=("$@")
while (($#)); do
  case "$1" in
    --dry-run) dry_run=1 ;;
    --force | -f | --no-provision | --quiet | -q | --help | -h) ;;
    *)
      case "${1%%=*}" in
        --secrets-file | --tag | --message | --profile | --mode | -m | --worker | --zone | -z | \
        --dispatch-namespace | --containers-rollout | --durable-objects-code-update-mode | --durable-objects-code-update-max-delay)
          if [[ "$1" != *=* ]]; then
            [[ -n "${2:-}" && "$2" != -* ]] || { echo "error: $1 needs a value." >&2; exit 1; }
            shift
          fi ;;
        *) echo "error: deploy must rebuild and verify downloads. Unsupported option or asset directory." >&2; exit 1 ;;
      esac ;;
  esac
  shift
done
if [[ -z "$dry_run" && "${ROLLTOP_WITHOUT_DOWNLOAD:-}" == 1 ]]; then
  echo "error: ROLLTOP_WITHOUT_DOWNLOAD is only for development and dry runs." >&2
  exit 1
fi
# Only the release workflow may take another Mac's word for the downloads.
unset ROLLTOP_VERIFIED
exec bun run --cwd server cf deploy --no-provision ${args[@]+"${args[@]}"}
