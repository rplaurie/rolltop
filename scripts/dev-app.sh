#!/usr/bin/env bash
# Builds the app and opens it. Quits an open copy first, because `open` would only
# bring that one forward.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

is_open() { pgrep -x -U "$UID" Rolltop >/dev/null; }

if is_open; then
  echo "Asking the open copy of Rolltop to quit..."
  # The same as choosing Quit, so the app saves the open note first. Never kill it.
  osascript -l JavaScript -e '
    ObjC.import("AppKit");
    $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.rolltop.app")
      .js.forEach(app => app.terminate);
  ' >/dev/null
  for _ in {1..60}; do
    is_open || break
    sleep 0.5
  done
  if is_open; then
    echo "error: Rolltop is still open after 30 seconds, so nothing was built." >&2
    echo "It may be asking about unsaved changes. Quit it, then run this again." >&2
    exit 1
  fi
fi

scripts/bundle-app.sh
open build/Rolltop.app
