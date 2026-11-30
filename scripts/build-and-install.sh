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
# Overridable only so scripts/build-and-install.test.js can run this against a
# scratch folder and a stub build; nobody sets them in normal use.
APP_SRC="${CXNOTES_APP_SRC:-$ROOT/macos/dist/CXNotes.app}"
APP_DST="${CXNOTES_APP_DST:-/Applications/CXNotes.app}"
BUILD_CMD="${CXNOTES_BUILD_CMD:-$ROOT/scripts/build-native-app.sh}"
EXE="$APP_DST/Contents/MacOS/CXNotes"
LAUNCH=1
[ "${1:-}" = "--no-launch" ] && LAUNCH=0

# In flight = sox is capturing the mic (dual-track) OR the app holds a WAV
# open. System audio is captured in-process since the native port, so a
# system-only recording has no sox and no helper process to look for; an open
# .wav file handle is the one sign both modes share.
in_flight() {
  pgrep -f 'sox -t coreaudio' >/dev/null && return 0
  local app files
  for app in $(pgrep -f 'CXNotes.app/Contents/MacOS/CXNotes$'); do
    # Read lsof's whole output BEFORE matching. \`lsof | grep -q\` lets grep
    # exit on the first match while lsof is still writing; lsof then dies of
    # SIGPIPE and, under \`pipefail\`, the pipeline FAILS — reading as "no
    # recording" exactly when one is running (fourth review, item 1).
    files="$(lsof -p "$app" 2>/dev/null || true)"
    case "$files" in *.wav|*.wav$'\n'*) return 0 ;; esac
  done
  return 1
}
if in_flight; then
  echo "[build-and-install] A recording is in flight. Stop it first." >&2
  exit 1
fi

"$BUILD_CMD"

# Again, immediately before the quit: the build takes minutes, and a meeting
# that started during it is exactly as unrepeatable as one running before it.
if in_flight; then
  echo "[build-and-install] A recording started during the build and is in flight. Nothing was quit or installed; stop it and run this again." >&2
  exit 1
fi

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
