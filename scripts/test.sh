#!/usr/bin/env bash
# Usage: scripts/test.sh [worker | linux | linux-server | mac | mac-server]
#
# Builds everything and runs all tests. Exits non-zero on the first failure. Without an
# argument, that needs a Mac. On GitHub, ci.yml runs the parts at the same time:
#
#   worker        builds the Worker and the download page, for the two parts with a server
#   linux         all that is the same everywhere
#   linux-server  the server and the clients in core/, against the Worker in `cf dev`
#   mac           only what needs macOS
#   mac-server    the app's own tests against the Worker in `cf dev`
#
# Run from anywhere; paths are relative to the repository root.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

parts=(worker linux linux-server mac mac-server)
part="${1:-}"
if [[ -n "$part" && " ${parts[*]} " != *" $part "* ]]; then
  echo "Usage: scripts/test.sh [$(printf '%s | ' "${parts[@]}" | sed 's/ | $//')]" >&2
  exit 2
fi
case "$part" in
  "" | mac*)
    if [[ "$(uname -s)" != Darwin ]]; then
      echo "error: this needs macOS. Without it, run the parts worker, linux and linux-server." >&2
      exit 1
    fi ;;
esac
for name in "${parts[@]}"; do
  if ! grep -Eq "(- part:|run: scripts/test\.sh) $name\$" .github/workflows/ci.yml; then
    echo "error: .github/workflows/ci.yml doesn't run the part \"$name\"." >&2
    exit 1
  fi
done

# Begins a step, and says whether to run it now. Its first argument is the part that it is in.
# Without one, every run stops, also of the other parts. Commands outside a step run in all.
step() {
  if [[ " ${parts[*]} " != *" $1 "* ]]; then
    echo "error: the step \"$*\" in scripts/test.sh names no part." >&2
    exit 2
  fi
  [[ -z "$part" || "$part" == "$1" ]] || return 1
  printf '\n==> %s\n' "$2"
}

need() {
  if ! command -v "$1" >/dev/null; then
    printf '%s\n' "$1 not found. $2" >&2
    exit 1
  fi
}
# Only `worker` compiles for the Worker. The others get what it made.
if [[ -z "$part" || "$part" == worker ]]; then
  need worker-build "Install it with:
  rustup target add wasm32-unknown-unknown && cargo install worker-build --locked"
fi
need bun "Install it: https://bun.com/docs/installation"
# bun starts cf, but cf can't load cloudflare.config.ts unless it runs on Node.js.
case "$part" in
  "" | worker | *-server) need node "Install Node.js 24: https://nodejs.org" ;;
esac

# The dry run builds the Worker and the download page, and uploads nothing. It
# doesn't need the packaged app; a real deploy does.
if step worker "server: config type check, worker-build and deploy dry run"; then
  (cd server && bun install --frozen-lockfile && bun run typecheck && ROLLTOP_WITHOUT_DOWNLOAD=1 bunx cf deploy --dry-run)
fi

# In these two crates, some tests do something else on macOS. The client asks it whether to trust
# a server, and waits for sockets with its `poll`. When the vault changes its key or commits a
# letter, SQLite writes through the drive's cache (F_FULLFSYNC). These are parts of the names of
# such tests. They run only on a Mac, and all others only on Linux.
mac_crates=(rolltop-client rolltop-vault)
mac_tests=(
  tls::tests::
  live::tests::
  tests::changing_the_key_
  _changes_its_key
  _during_a_key_change_
  tests::a_failed_key_change_
  _survives_a_key_change_
  _whose_key_was_changed_
  tests::a_commit_is_all_or_nothing
  tests::a_new_key_takes_letters_
)

if step linux "core: cargo test of the other crates"; then
  cargo test --manifest-path core/Cargo.toml --workspace "${mac_crates[@]/#/--exclude=}" --locked
fi

if step linux "core: cargo test of the client and the vault, without what needs macOS"; then
  cargo test --manifest-path core/Cargo.toml "${mac_crates[@]/#/--package=}" --locked -- "${mac_tests[@]/#/--skip=}"
fi

if step mac "core: cargo test of what needs macOS"; then
  # A name that fits no test would leave it to Linux without a word.
  names="$(cargo test --quiet --manifest-path core/Cargo.toml "${mac_crates[@]/#/--package=}" --locked -- --list)"
  for name in "${mac_tests[@]}"; do
    [[ "$names" == *"$name"* ]] || { echo "error: no test fits \"$name\" in scripts/test.sh." >&2; exit 1; }
  done
  cargo test --manifest-path core/Cargo.toml "${mac_crates[@]/#/--package=}" --locked -- "${mac_tests[@]}"
fi

# The server's build of rolltop-wire: no default features, so no Argon2id.
if step linux "core: rolltop-wire for wasm32"; then
  cargo build --manifest-path core/Cargo.toml -p rolltop-wire --no-default-features \
    --target wasm32-unknown-unknown --locked
fi

if step linux "server: cargo test"; then
  cargo test --manifest-path server/Cargo.toml --locked
fi

if step linux-server "server: integration tests against cf dev"; then
  (cd server && bun install --frozen-lockfile)
  scripts/test-server.sh
fi

if step linux "third-party licences: check that the lists are up to date"; then
  # The check itself uses no network. On Linux, the builds above don't get the crates that only
  # the app or the Worker has.
  cargo fetch --manifest-path core/Cargo.toml --target aarch64-apple-darwin --locked
  cargo fetch --manifest-path server/Cargo.toml --target wasm32-unknown-unknown --locked
  scripts/licences.ts --check
fi

if step linux "releases: which jobs run, and on what"; then
  scripts/test-workflow.ts
fi

if step linux "releases: versions, notes, GitHub releases and the download page, with a local remote"; then
  scripts/test-release.sh
  scripts/test-site.sh
fi

if step linux "releases: publishing by hand, with stand-ins for the feed, the app and the deploy"; then
  # It works offline, with the crates of both workspaces.
  cargo fetch --manifest-path core/Cargo.toml --locked
  cargo fetch --manifest-path server/Cargo.toml --locked
  scripts/test-publish.sh
fi

# People also publish from their Macs. So this tests what differs there, always with macOS's own
# bash 3.2, sed and other tools, also if newer ones are installed.
if step mac "releases: signing, and the scripts that people run, with macOS's own tools"; then
  (
    PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
    for script in scripts/*.sh; do /bin/bash -n "$script"; done
    cargo fetch --manifest-path core/Cargo.toml --locked
    cargo fetch --manifest-path server/Cargo.toml --locked
    scripts/test-signing.sh
    scripts/test-site.sh
    scripts/test-publish.sh --short
  )
fi

# With only the Command Line Tools installed, Swift Testing is present but not on
# the default search paths. Xcode doesn't need these flags.
swift_flags=(--disable-keychain --package-path app)
dev_dir="$(xcode-select -p 2>/dev/null || true)"
if [[ "$dev_dir" == */CommandLineTools ]]; then
  frameworks="$dev_dir/Library/Developer/Frameworks"
  libs="$dev_dir/Library/Developer/usr/lib"
  swift_flags+=(
    -Xswiftc -F -Xswiftc "$frameworks"
    -Xlinker -rpath -Xlinker "$frameworks"
    -Xlinker -rpath -Xlinker "$libs"
  )
fi

if step mac "app: disk image, updates and Swift tests without a server"; then
  # Those that need one skip themselves, and the next part runs only them, by their names.
  others="$(grep -rl 'ROLLTOP_TEST_SERVER' app/Tests | grep -v 'ServerTests\.swift$' || true)"
  [[ -z "$others" ]] || { echo "error: tests that need a server belong into a suite *ServerTests: $others" >&2; exit 1; }
  (
    unset ROLLTOP_TEST_SERVER
    temp="$(mktemp -d "${TMPDIR:-/tmp}/rolltop-mac-tests.XXXXXX")"
    pids=()
    names=()
    clean_up() {
      for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
      wait || true
      rm -rf "$temp"
    }
    trap clean_up EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # Keep each test's output together. A failure in any one fails the job.
    start_test() {
      local name="$1"
      shift
      echo "Starting $name"
      "$@" > "$temp/$name.log" 2>&1 &
      pids+=("$!")
      names+=("$name")
    }

    # The disk image uses a stand-in app. Updates need Sparkle from the Swift build.
    start_test "disk image" scripts/test-dmg.sh
    scripts/build-core.sh
    swift build --build-tests "${swift_flags[@]}"
    start_test "updates" scripts/test-updates.ts

    # The window tests take turns with the keyboard. Give them their own main thread
    # while the editor and model tests run. SwiftPM locks even a --skip-build, so
    # clone the build on APFS to give the second process its own lock.
    cp -cR app/.build "$temp/build"
    windows='^RolltopTests[./]'
    run=(swift test --skip-build "${swift_flags[@]}")
    start_test "window tests" "${run[@]}" --scratch-path "$temp/build" --filter "$windows"
    start_test "other Swift tests" "${run[@]}" --skip "$windows"

    status=0
    for i in "${!pids[@]}"; do
      name="${names[i]}"
      printf '\n==> %s\n' "$name"
      if ! wait "${pids[i]}"; then
        echo "FAILED  $name" >&2
        status=1
      fi
      unset 'pids[i]'
      cat "$temp/$name.log"
    done
    exit "$status"
  )
fi

# The app's steps with the account window, with two Macs that sync and with letters. A Mac has to
# run the server for them, with the Worker that the first part has built.
if step mac-server "app: swift test of what needs a server"; then
  (cd server && bun install --frozen-lockfile)
  scripts/test-server.sh swift test "${swift_flags[@]}" --filter 'ServerTests'
fi

printf '\n==> All tests%s passed\n' "${part:+ of the part $part}"
