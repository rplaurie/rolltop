#!/usr/bin/env bash
# Run only during publication, after the build and before replacing the Worker.
set -euo pipefail
cd "$(dirname "$0")/../server"
: "${CLOUDFLARE_ACCOUNT_ID:?Missing Cloudflare account ID}" "${CLOUDFLARE_API_TOKEN:?Set CLOUDFLARE_API_TOKEN in the release environment}"

database="$(bun -e 'import config from "./cloudflare.config.ts"; console.log(config.worker.env.DB.id)')"
# Noninteractive cf prints a JSON array. Fail closed if that changes.
pending_count() {
  bunx cf d1 migrations list "$database" |
    jq -e 'if type == "array" then length else error("expected a D1 migration list") end'
}

# A retry may already have applied every file.
pending="$(pending_count)"
if [[ "$pending" == 0 ]]; then
  echo "D1 is up to date."
  exit
fi
bunx cf d1 migrations apply "$database" </dev/null
pending="$(pending_count)"
if [[ "$pending" != 0 ]]; then
  echo "error: D1 still has unapplied migrations. Stopping before deploy." >&2
  exit 1
fi
