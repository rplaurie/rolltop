#!/usr/bin/env bash
# Runs the integration tests against the Worker in `cf dev`: the server's own, in
# server/tests/, and the account, sync and letters clients' in core/. With
# arguments, it runs those as a command instead, for example `swift test`, whose tests of
# the account window use the same server.
#
# Each run gets its own folder, database, secrets and ports, so several can run at the
# same time and nothing is left behind. It never contacts Cloudflare: the database has a
# made-up id, whatever cloudflare.config.ts says.
#
# The app's own tests, `swift test`, use only some of the servers, so only those start for them.
#
# It tests the Worker that is in server/build. Build that first, for example with
# `bun run deploy --dry-run`; `scripts/test.sh worker` does.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
server="$root/server"
export CF_SEND_TELEMETRY=false

if [[ ! -f "$server/build/index.js" || ! -d "$server/node_modules" ]]; then
  echo "error: server/build or server/node_modules is missing. Run scripts/test.sh worker, which makes both." >&2
  exit 1
fi

temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-test-server.XXXXXX")"
pids=()
clean_up() {
  # cf stops the processes it started.
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" 2>/dev/null || true; done
  rm -rf "$temp"
}
trap clean_up EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Workers that run locally find each other here. These shouldn't.
export CLOUDFLARE_DEV_REGISTRY_PATH="$temp/registry"
database="00000000-0000-4000-8000-000000000000"

# A project that uses the real configuration and build, but has its own state. The second
# argument is the largest size of its database, and of all its vaults, instead of the
# configured ones. The third is the address of the Cloudflare Access team whose members may
# see /admin. Without it, nobody can, whatever cloudflare.config.ts says.
make_project() {
  local project="$temp/$1" limits="" access
  if [[ -n "${2:-}" ]]; then
    limits="DATABASE_MAX_BYTES: bindings.text(\"$2\"), VAULTS_MAX_BYTES: bindings.text(\"$2\"),"
  fi
  access="ACCESS_TEAM_DOMAIN: bindings.text(\"${3:-}\"), ACCESS_AUDIENCE: bindings.text(\"${3:+page}\"),"
  mkdir "$project"
  ln -s "$server/build" "$server/public" "$server/node_modules" "$project/"
  cp "$server/package.json" "$project/"
  cat > "$project/cloudflare.config.ts" <<TS
import { bindings } from "cf/config";
import config from "$server/cloudflare.config.ts";
const { worker } = config;
const DB = bindings.d1({ name: "test", id: "$database" });
const entrypoint = "worker.js";
export default { ...config, worker: { ...worker, entrypoint, env: { ...worker.env, DB, $limits $access } } };
TS
  # cf's local tools can run SQL in a Durable Object only if it extends `DurableObject`,
  # which one made by worker-build doesn't. The tests need it to let time pass and to see
  # what is stored. A vault with a table `broken` fails, for the tests of trying again.
  cat > "$project/worker.js" <<'JS'
import { DurableObject } from "cloudflare:workers";
import Worker, { Mailbox as RealMailbox, Vault as RealVault } from "./build/index.js";
export default Worker;
export class Vault extends DurableObject {
  constructor(state, env) {
    super(state, env);
    this.real = new RealVault(state, env);
  }
  fetch(...args) {
    const broken = "SELECT 1 FROM sqlite_schema WHERE name = 'broken'";
    if (this.ctx.storage.sql.exec(broken).toArray().length) throw new Error("broken");
    return this.real.fetch(...args);
  }
}
export class Mailbox extends DurableObject {
  constructor(state, env) {
    super(state, env);
    this.real = new RealMailbox(state, env);
  }
  fetch(...args) { return this.real.fetch(...args); }
  alarm(...args) { return this.real.alarm(...args); }
  webSocketMessage(...args) { return this.real.webSocketMessage(...args); }
  webSocketClose(...args) { return this.real.webSocketClose(...args); }
  webSocketError(...args) { return this.real.webSocketError(...args); }
}
JS
  cat > "$project/wrangler.config.ts" <<'TS'
import { defineWranglerConfig } from "wrangler/experimental-config";
export default defineWranglerConfig({ assetsDirectory: "public" });
TS
}

start_server() {
  cd "$temp/$1"
  # Not `bunx`, which doesn't pass signals on.
  node node_modules/.bin/cf dev --port 0 --inspector-port 0 > "$temp/$1.log" 2>&1 &
  pids+=($!)
  echo "$!" > "$temp/$1.pid"
  cd "$root"
}

# Prints the server's address once it answers.
address_of() {
  local log="$temp/$1.log" pid url
  pid="$(cat "$temp/$1.pid")"
  for _ in $(seq 1 300); do
    url="$(sed -n 's/.*Ready on \(http:[^ ]*\).*/\1/p' "$log" | head -n 1)"
    if [[ -n "$url" ]] && curl -fs -o /dev/null "$url/health"; then
      echo "$url"
      return
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  echo "error: cf dev didn't start:" >&2
  cat "$log" >&2
  return 1
}

# `swift test` needs only the two servers that always start.
everything=1
[[ "${1:-}" != swift ]] || everything=""

make_project full
make_project without-secrets
cargo run --quiet --manifest-path "$server/Cargo.toml" --locked --example new-secrets > "$temp/full/.dev.vars"
(cd "$temp/full" && node node_modules/.bin/cf d1 migrations apply "$database" \
  --local --dir "$server/migrations" > "$temp/migrations.log" 2>&1) || {
  cat "$temp/migrations.log" >&2
  exit 1
}

if [[ -n "$everything" ]]; then
  # A stand-in for the Access team.
  bun "$server/tests/access-team.ts" > "$temp/access-team.log" 2>&1 &
  pids+=($!)
  for _ in $(seq 1 100); do
    team="$(sed -n 's/^Ready on //p' "$temp/access-team.log")"
    [[ -z "$team" ]] || break
    sleep 0.1
  done
  if [[ -z "$team" ]]; then
    echo "error: the stand-in for Cloudflare Access didn't start:" >&2
    cat "$temp/access-team.log" >&2
    exit 1
  fi

  # For the tests that start and stop a server of their own.
  make_project restarts
  # For the tests of a server that is almost full, and of /admin.
  make_project small 4000000 "$team"
  for project in restarts small; do
    cp "$temp/full/.dev.vars" "$temp/$project/"
    mkdir -p "$temp/$project/.cloudflare/state/v3"
    cp -R "$temp/full/.cloudflare/state/v3/d1" "$temp/$project/.cloudflare/state/v3/"
  done
fi

start_server full
start_server without-secrets
[[ -z "$everything" ]] || start_server small
url="$(address_of full)"
url_without_secrets="$(address_of without-secrets)"

export ROLLTOP_TEST_SERVER="$url"
export ROLLTOP_TEST_SERVER_WITHOUT_SECRETS="$url_without_secrets"
if [[ -n "$everything" ]]; then
  url_small="$(address_of small)"
  export ROLLTOP_TEST_SMALL_SERVER="$url_small"
  export ROLLTOP_TEST_ACCESS_TEAM="$team"
  export ROLLTOP_TEST_DATABASE="$database"
  export ROLLTOP_TEST_PROJECT="$temp/restarts"
  export ROLLTOP_TEST_LOG="$temp/full.log"
  # Everything that the server at ROLLTOP_TEST_SERVER stores.
  export ROLLTOP_TEST_STORAGE="$temp/full/.cloudflare/state"
fi
run_tests() {
  if (($#)); then
    "$@"
  else
    cargo test --manifest-path "$server/Cargo.toml" --locked --test accounts --test vault --test space --test letters -- --ignored &&
      cargo test --manifest-path "$root/core/Cargo.toml" --locked -p rolltop-ffi --test accounts --test live --test letters --test vaults -- --ignored &&
      cargo test --manifest-path "$root/core/Cargo.toml" --locked -p rolltop-sync --test server --test live -- --ignored &&
      cargo test --manifest-path "$root/core/Cargo.toml" --locked -p rolltop-letters --test server -- --ignored
  fi
}
if ! run_tests "$@"; then
  echo "The server's log:" >&2
  grep -v " 200 OK\| 4[0-9][0-9] " "$temp/full.log" >&2 || true
  exit 1
fi
