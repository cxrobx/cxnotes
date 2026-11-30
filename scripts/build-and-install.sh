#!/bin/bash
# Build the native CXNotes.app and install it to /Applications.
#
#   scripts/build-and-install.sh            build, install, relaunch, verify
#   scripts/build-and-install.sh --no-launch
#
# Refuses to run while a recording is in flight: replacing the app mid-meeting
# destroys a recording that cannot be taken again.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="$ROOT/macos/dist/CXNotes.app"
APP_DST="/Applications/CXNotes.app"
EXE="$APP_DST/Contents/MacOS/CXNotes"
LAUNCH=1
[ "${1:-}" = "--no-launch" ] && LAUNCH=0

if pgrep -f 'sox -t coreaudio' >/dev/null || [ -n "$(find "$HOME/Library/Application Support/CXNotes" -maxdepth 1 -name recording.lock -mmin -1 2>/dev/null)" ]; then
  echo "[build-and-install] A recording is in flight (sox is capturing). Stop it first." >&2
  exit 1
fi

"$ROOT/scripts/build-native-app.sh"

echo "[build-and-install] quitting the running app (lets the quit drain run, invariant #21)"
osascript -e 'tell application id "com.christopherrobinson.cxnotes" to quit' 2>/dev/null || true
for _ in $(seq 1 50); do pgrep -f "$EXE" >/dev/null || break; sleep 0.2; done
pkill -f "$EXE" 2>/dev/null || true

echo "[build-and-install] installing to $APP_DST"
rm -rf "$APP_DST"
ditto "$APP_SRC" "$APP_DST"

[ "$LAUNCH" = 1 ] || { echo "[build-and-install] installed (not launched)"; exit 0; }

# Verify the way a Dock launch sees the world (gotcha #14): launchd's bare PATH.
LOG="$(mktemp -t cxnotes-dock).log"
echo "[build-and-install] dependency check under the GUI PATH → $LOG"
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" "$EXE" --check-dependencies | tee "$LOG"

open "$APP_DST"
sleep 3
pgrep -f "$EXE" >/dev/null && echo "[build-and-install] app running" || { echo "[build-and-install] APP NOT RUNNING" >&2; exit 1; }
