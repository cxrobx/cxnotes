#!/bin/bash
# Gotcha #26 repro aid: log coreaudiod/replayd health once a second, flushed to
# disk, so a freeze that ends in a forced power-off still leaves the numbers.
# A healthy coreaudiod has ~15-40 threads; the 2026-09-25 deadlock had 474.
#
#   scripts/audio-hang-watch.sh            # until Ctrl-C
#   scripts/audio-hang-watch.sh 600        # for 600 s
#
# Output: ~/Library/Logs/CXNotes/audio-hang-watch.log
set -u
OUT="$HOME/Library/Logs/CXNotes/audio-hang-watch.log"
mkdir -p "$(dirname "$OUT")"
END=$(( $(date +%s) + ${1:-999999} ))
echo "=== start $(date -u +%FT%TZ) ===" >> "$OUT"
while [ "$(date +%s)" -lt "$END" ]; do
  line="$(date -u +%FT%TZ)"
  for name in coreaudiod replayd WindowServer; do
    pid=$(/usr/bin/pgrep -x "$name" | head -1)
    if [ -z "$pid" ]; then line="$line $name=down"; continue; fi
    threads=$(( $(/bin/ps -M -p "$pid" 2>/dev/null | wc -l) - 1 ))
    st=$(/bin/ps -o stat=,%cpu= -p "$pid" 2>/dev/null | tr -s ' ')
    line="$line $name=$pid:t$threads:${st// /:}"
  done
  sox=$(/usr/bin/pgrep -f 'sox -t coreaudio' | wc -l | tr -d ' ')
  # System audio is captured INSIDE the app since the native port, so there is
  # no helper process to count; report the app's threads and whether it holds
  # a WAV open (i.e. is capturing) instead.
  app=$(/usr/bin/pgrep -f 'CXNotes.app/Contents/MacOS/CXNotes$' | head -1)
  if [ -n "$app" ]; then
    at=$(( $(/bin/ps -M -p "$app" 2>/dev/null | wc -l) - 1 ))
    wav=$(/usr/sbin/lsof -p "$app" 2>/dev/null | grep -c '\.wav$')
    appinfo="cxnotes=$app:t$at:wav$wav"
  else
    appinfo="cxnotes=down"
  fi
  echo "$line sox=$sox $appinfo" >> "$OUT"
  /bin/sync
  sleep 1
done
