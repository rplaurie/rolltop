#!/usr/bin/env bash
# Builds everything and runs all tests. Exits non-zero on the first failure.
# Run from anywhere; paths are relative to the repository root.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

step() { printf '\n==> %s\n' "$*"; }

step "core: cargo test"
cargo test --manifest-path core/Cargo.toml --workspace --locked

# The server's build of rolltop-wire: no default features, so no Argon2id.
step "core: rolltop-wire for wasm32"
cargo build --manifest-path core/Cargo.toml -p rolltop-wire --no-default-features \
  --target wasm32-unknown-unknown --locked

step "server: cargo test"
cargo test --manifest-path server/Cargo.toml --locked

step "server: config type check, worker-build and deploy dry run"
if ! command -v worker-build >/dev/null; then
  echo "worker-build not found. Install it with:" >&2
  echo "  rustup target add wasm32-unknown-unknown && cargo install worker-build --locked" >&2
  exit 1
fi
if ! command -v bun >/dev/null; then
  echo "bun not found. Install it: https://bun.com/docs/installation" >&2
  exit 1
fi
# bun starts cf, but cf can't load cloudflare.config.ts unless it runs on Node.js.
if ! command -v node >/dev/null; then
  echo "node not found. Install Node.js 24: https://nodejs.org" >&2
  exit 1
fi
# The dry run builds the Worker and the download page, and uploads nothing. It
# doesn't need the packaged app; a real deploy does.
(cd server && bun install --frozen-lockfile && bun run typecheck && ROLLTOP_WITHOUT_DOWNLOAD=1 bunx cf deploy --dry-run)

step "server: integration tests against cf dev"
scripts/test-server.sh

# After the builds above, which download the crates it reads.
step "third-party licences: check that the lists are up to date"
scripts/licences.ts --check

step "releases: versions, notes and GitHub releases, with a local remote"
scripts/test-release.sh
scripts/test-signing.sh

step "releases: publishing by hand, with stand-ins for the feed, the app and the deploy"
scripts/test-publish.sh

step "releases: the disk image, with a stand-in app"
scripts/test-dmg.sh

step "core: build static library and Swift bindings"
scripts/build-core.sh

step "app: swift build"
swift build --disable-keychain --package-path app

step "app: updates, with a stand-in app and a local feed"
scripts/test-updates.ts

step "app: swift test"
# With only the Command Line Tools installed, Swift Testing is present but not on
# the default search paths. Xcode doesn't need these flags.
swift_test_flags=()
dev_dir="$(xcode-select -p 2>/dev/null || true)"
if [[ "$dev_dir" == */CommandLineTools ]]; then
  frameworks="$dev_dir/Library/Developer/Frameworks"
  libs="$dev_dir/Library/Developer/usr/lib"
  swift_test_flags=(
    -Xswiftc -F -Xswiftc "$frameworks"
    -Xlinker -rpath -Xlinker "$frameworks"
    -Xlinker -rpath -Xlinker "$libs"
  )
fi
# With a local server, for the tests of the account window.
scripts/test-server.sh swift test --disable-keychain --package-path app ${swift_test_flags[@]+"${swift_test_flags[@]}"}

step "All tests passed"
