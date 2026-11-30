---
description: Build, sign, install and verify the native CXNotes app
---

# Ship CXNotes

Build the native Swift menu-bar app (`macos/`), bundle and sign it, install it
to /Applications and verify it the way a user launches it. Standing rule: always
rebuild before relaunching after code changes.

**Working directory: the repository root.** Not `~/Projects/notes4chris`, the
archived pre-2026-08-07 tree; `git remote -v` should say `cxrobx/cxnotes`.

`scripts/build-and-install.sh` does steps 0–6 in one go. Run the steps by hand
when one fails, or when you need to report each.

## Steps

0. **Check nothing is recording.** Replacing the app mid-meeting destroys a
   recording that cannot be taken again — the one irreversible step.
   ```bash
   ps aux | grep -v grep | grep -E 'sox -t coreaudio'   # expect NO output
   ```
   Any output means a recording is in flight: **stop and ask**.

1. **Test**, then **build + sign**:
   ```bash
   swift test --package-path macos
   npm test
   scripts/build-native-app.sh          # → macos/dist/CXNotes.app
   ```
   The identity is the first "Developer ID Application" in the keychain unless
   `CXNOTES_SIGN_IDENTITY` is set. Keep it stable: every TCC grant (Microphone,
   Screen Recording, System Audio Recording, Calendar) is keyed to it.

2. **Check the bundle** before installing it:
   ```bash
   codesign --verify --strict --verbose=1 macos/dist/CXNotes.app
   codesign -d --entitlements - macos/dist/CXNotes.app 2>/dev/null | grep -E 'audio-input|calendars'
   for k in LSUIElement NSMicrophoneUsageDescription NSScreenCaptureUsageDescription \
            NSAudioCaptureUsageDescription NSCalendarsUsageDescription NSCalendarsFullAccessUsageDescription; do
     /usr/libexec/PlistBuddy -c "Print :$k" macos/dist/CXNotes.app/Contents/Info.plist >/dev/null || echo "MISSING $k"
   done
   ```
   A missing `NSAudioCaptureUsageDescription` makes the call tap record zeros
   with no prompt and no error (gotcha #24).

3. **Quit the running app gracefully** — quitting is what drains its children
   and finalises a live WAV (invariant #21):
   ```bash
   osascript -e 'tell application id "com.christopherrobinson.cxnotes" to quit' 2>/dev/null || true
   while pgrep -f '/Applications/CXNotes.app/Contents/MacOS/CXNotes' >/dev/null; do sleep 0.2; done
   pkill -9 sox 2>/dev/null || true      # orphans from a crash (gotcha #4)
   ```

4. **Install**:
   ```bash
   rm -rf /Applications/CXNotes.app && ditto macos/dist/CXNotes.app /Applications/CXNotes.app
   ```

5. **Verify the way a Dock launch sees the world** (gotcha #14). A terminal
   launch passes your shell's PATH through and proves nothing:
   ```bash
   env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" \
     /Applications/CXNotes.app/Contents/MacOS/CXNotes --check-dependencies
   ```
   Every line should read OK: sox, system audio, transcription, AI summary, mic.

6. **Relaunch and check it is alive**:
   ```bash
   open /Applications/CXNotes.app; sleep 3
   pgrep -f '/Applications/CXNotes.app/Contents/MacOS/CXNotes' >/dev/null && echo "app running"
   ps aux | grep -v grep | grep -c 'sox -t coreaudio'     # expect 0 when idle
   tail -20 ~/Library/Logs/CXNotes/cxnotes.log
   /Applications/CXNotes.app/Contents/MacOS/CXNotes --sck-audio-capture --check   # SCK permitted?
   ```
   The first launch of a newly signed build may re-ask for Screen Recording,
   Microphone and Calendar (TCC keys on the signature, gotcha #7).

Report: the version, the signing identity, whether the app is running, the sox
orphan count, and whether the dependency check passed under the bare PATH.
