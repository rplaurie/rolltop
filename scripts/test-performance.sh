#!/usr/bin/env bash
# Measures how long the app holds up its main thread while it is used with a very big vault,
# and fails if something takes longer than its limit. Takes about a minute after the build.
#
# Uses a release build of its own and a made-up vault, both in app/.build/performance. It
# opens windows and types in them, so leave the Mac alone while it runs.
#
# With an argument, it runs only the tests whose name matches, for example `writing`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

scripts/build-core.sh

# As in scripts/test.sh.
flags=(--disable-keychain --package-path app --scratch-path app/.build/performance -c release -Xswiftc -enable-testing)
dev_dir="$(xcode-select -p 2>/dev/null || true)"
if [[ "$dev_dir" == */CommandLineTools ]]; then
  frameworks="$dev_dir/Library/Developer/Frameworks"
  libs="$dev_dir/Library/Developer/usr/lib"
  flags+=(
    -Xswiftc -F -Xswiftc "$frameworks"
    -Xlinker -rpath -Xlinker "$frameworks"
    -Xlinker -rpath -Xlinker "$libs"
  )
fi
swift build --build-tests "${flags[@]}"

load="$(sysctl -n vm.loadavg | awk '{ print int($2) }')"
if (( load >= $(sysctl -n hw.ncpu) )); then
  echo "Other programs keep this Mac busy (load $load), so the times will be too long." >&2
fi

results="$(mktemp)"
trap 'rm -f "$results"' EXIT
status=0
ROLLTOP_PERFORMANCE="$root/app/.build/performance/vault" \
  swift test --skip-build "${flags[@]}" --filter "PerformanceTests/${1:-}" > "$results" 2>&1 || status=$?

if ! grep '^PERF' "$results" | sed 's/^PERF //'; then
  cat "$results" >&2
  exit 1
fi
if (( status != 0 )); then
  echo >&2
  grep '✘' "$results" >&2 || cat "$results" >&2
  exit "$status"
fi
