#!/usr/bin/env bash
# Usage: scripts/test.sh [linux | mac]
#
# Builds everything and runs all tests. Exits non-zero on the first failure. Without an
# argument, that needs a Mac. On GitHub, ci.yml runs the two parts at the same time: `linux`
# on Linux, and `mac`, with only what needs macOS, on a Mac.
#
# Run from anywhere; paths are relative to the repository root.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

part="${1:-}"
case "$part" in
  "" | linux | mac) ;;
  *) echo "Usage: scripts/test.sh [linux | mac]" >&2; exit 2 ;;
esac
if [[ "$part" != linux && "$(uname -s)" != Darwin ]]; then
  echo "error: only \`scripts/test.sh linux\` runs without macOS." >&2
  exit 1
fi
for name in linux mac; do
  if ! grep -q "^ *- part: $name\$" .github/workflows/ci.yml; then
    echo "error: .github/workflows/ci.yml doesn't run the part \"$name\"." >&2
    exit 1
  fi
done

# Begins a step, and says whether to run it now. Its first argument is the part that it is in.
# Without one, every run stops, also of the other part. Commands outside a step run in both.
step() {
  case "$1" in
    linux | mac) ;;
    *) echo "error: the step \"$*\" in scripts/test.sh is neither in the part linux nor mac." >&2; exit 2 ;;
  esac
  [[ -z "$part" || "$part" == "$1" ]] || return 1
  printf '\n==> %s\n' "$2"
}

need() {
  if ! command -v "$1" >/dev/null; then
    printf '%s\n' "$1 not found. $2" >&2
    exit 1
  fi
}
need worker-build "Install it with:
  rustup target add wasm32-unknown-unknown && cargo install worker-build --locked"
need bun "Install it: https://bun.com/docs/installation"
# bun starts cf, but cf can't load cloudflare.config.ts unless it runs on Node.js.
need node "Install Node.js 24: https://nodejs.org"

# These two do something else on macOS: the client asks it whether to trust a server, and waits
# for sockets with its `poll`. The vault has SQLite write through the drive's cache (F_FULLFSYNC).
mac_crates=(rolltop-client rolltop-vault)

if step linux "core: cargo test, without what needs macOS"; then
  cargo test --manifest-path core/Cargo.toml --workspace "${mac_crates[@]/#/--exclude=}" --locked
fi

if step mac "core: cargo test of what needs macOS"; then
  cargo test --manifest-path core/Cargo.toml "${mac_crates[@]/#/--package=}" --locked
fi

# The server's build of rolltop-wire: no default features, so no Argon2id.
if step linux "core: rolltop-wire for wasm32"; then
  cargo build --manifest-path core/Cargo.toml -p rolltop-wire --no-default-features \
    --target wasm32-unknown-unknown --locked
fi

if step linux "server: cargo test"; then
  cargo test --manifest-path server/Cargo.toml --locked
fi

# The dry run builds the Worker and the download page, and uploads nothing. It
# doesn't need the packaged app; a real deploy does.
if step linux "server: config type check, worker-build and deploy dry run"; then
  (cd server && bun install --frozen-lockfile && bun run typecheck && ROLLTOP_WITHOUT_DOWNLOAD=1 bunx cf deploy --dry-run)
fi

if step linux "server: integration tests against cf dev"; then
  scripts/test-server.sh
fi

if step linux "third-party licences: check that the lists are up to date"; then
  # The check itself uses no network. On Linux, the builds above don't get the crates that only
  # the app or the Worker has.
  cargo fetch --manifest-path core/Cargo.toml --target aarch64-apple-darwin --locked
  cargo fetch --manifest-path server/Cargo.toml --target wasm32-unknown-unknown --locked
  scripts/licences.ts --check
fi

# The scripts for releases run on Macs, with macOS's own bash 3.2, sed, plutil and ditto.
if step mac "releases: versions, notes and GitHub releases, with a local remote"; then
  scripts/test-release.sh
  scripts/test-signing.sh
fi

if step mac "releases: publishing by hand, with stand-ins for the feed, the app and the deploy"; then
  # It works offline, with the crates of both workspaces.
  cargo fetch --manifest-path core/Cargo.toml --locked
  cargo fetch --manifest-path server/Cargo.toml --locked
  scripts/test-publish.sh
fi

if step mac "releases: the disk image, with a stand-in app"; then
  scripts/test-dmg.sh
fi

if step mac "core: build static library and Swift bindings"; then
  scripts/build-core.sh
fi

if step mac "app: swift build"; then
  swift build --disable-keychain --package-path app
fi

if step mac "app: updates, with a stand-in app and a local feed"; then
  scripts/test-updates.ts
fi

if step mac "app: swift test"; then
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
  # With a local server, for the tests of the account window. A Mac has to run it, so it also
  # builds the Worker: that takes less time than to wait for the one from the other part.
  (cd server && bun install --frozen-lockfile && ROLLTOP_WITHOUT_DOWNLOAD=1 bunx cf build)
  scripts/test-server.sh swift test --disable-keychain --package-path app ${swift_test_flags[@]+"${swift_test_flags[@]}"}
fi

printf '\n==> All tests%s passed\n' "${part:+ of the part $part}"
