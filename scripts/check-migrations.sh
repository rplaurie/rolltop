#!/usr/bin/env bash
# Usage: scripts/check-migrations.sh <hash>
#
# Fails unless the hash is that of the current commit's server/migrations. The release
# workflow deploys only then: someone has to apply new migrations to the live database first,
# and says so by saving the new hash. Editing or removing a migration changes it too.
set -euo pipefail

approved="${1:-}"
cd "$(dirname "$0")/.."

current="$(git rev-parse HEAD:server/migrations)"
[[ "$approved" != "$current" ]] || exit 0
cat >&2 <<MESSAGE
error: server/migrations isn't what was last approved, so nothing was deployed.

1. Apply the new migrations to the live database, from server/ at this commit. The uuid is
   in server/cloudflare.config.ts:

     bunx cf d1 migrations list <uuid>
     bunx cf d1 migrations apply <uuid>

2. Say that this is done:

     gh variable set MIGRATIONS_APPLIED --env release --body $current

3. Run the failed job of this workflow again.
MESSAGE
exit 1
