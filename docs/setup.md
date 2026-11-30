# Environment & Setup

## Prerequisites

| Dependency | Purpose | Install |
|------------|---------|---------|
| macOS 13+ | ScreenCaptureKit requires it (call audio needs 14.2+) | — |
| Xcode / CLT (`swift`) | Builds the native app in `macos/` | `xcode-select --install` |
| sox | Microphone capture and audio post-processing | `brew install sox` |
| Screen Recording grant | **System audio capture** (ScreenCaptureKit) | Granted on first record |
| Parakeet via `uv` (or whisper.cpp) | Local speech-to-text | `setup.sh` |
| One summariser CLI | Notes and filing (`codex`, `claude` or `ollama`) | see README |
| Node.js 20+ | Only for the MCP server, the Watch receiver and the JS test suite | `brew install node` |

## Quick Start

```bash
git clone <repo-url>
cd cxnotes
./setup.sh                      # sox, cmake, whisper.cpp + model, Parakeet, builds macos/
scripts/build-and-install.sh    # bundle, sign, install /Applications/CXNotes.app, launch
```

For a build without installing: `scripts/build-native-app.sh` → `macos/dist/CXNotes.app`.
Tests: `swift test --package-path macos` (the app) and `npm install && npm test`
(the Node side and the British-English gate).

Signing uses the first "Developer ID Application" identity in the keychain, or
`CXNOTES_SIGN_IDENTITY` (`-` for ad-hoc). Keep it the same between builds:
Microphone, Screen Recording, System Audio Recording and Calendar grants are
keyed to the app's signature, and since the four helpers were folded in, one
grant covers each.

## System Audio Capture

System audio — the other side of a call — is captured by **ScreenCaptureKit**,
in-process (`macos/Sources/CXNotesCapture/SCKAudio`). It needs **no virtual audio device**
and no change to your output device. The only prerequisite is the macOS
**Screen Recording** grant, which the app prompts for on first record
(System Settings → Privacy & Security → Screen Recording).

Check the state at any time:

```bash
/Applications/CXNotes.app/Contents/MacOS/CXNotes --sck-audio-capture --check
# STATUS: ScreenCaptureKit available and permitted
```

`resolveSystemCaptureMethod()` in `CXNotesRecording/Recorder.swift` is the whole decision,
and it has exactly one success case:

| Condition | Result |
|---|---|
| SCK available **and** permitted | `sck` — records |
| Capture module unavailable | Throws: *reinstall CXNotes* |
| Grant refused | Throws: *grant Screen Recording, then restart* |
| SCK unavailable | Throws: *requires macOS 13 or later* |

### There is no fallback, deliberately

A sox+BlackHole fallback used to sit behind this. It was removed because it
could not fail loudly. BlackHole is a virtual **cable**: unless system output is
routed into it via a Multi-Output Device it carries nothing, so the fallback
wrote a correctly-sized, digitally-silent WAV and you found out after the
meeting. Across 58 recorded sessions it engaged **once**, and that session was a
total loss (`2026-06-16_21-06-11` — no transcript, no notes).

A refusal before you hit record costs seconds. A silent recording costs the
meeting. So the failure modes above are hard errors with one specific fix each,
rather than a detour.

The same reasoning governs the mid-flight case. If SCK starts but delivers no
bytes within `SCK_START_TIMEOUT_MS` (8s), the session **warns and keeps
recording** — it no longer switches methods. The microphone track is still
worth having, a late SCK can still recover, and `sckSilentWarning()` names the
live output device so the warning is diagnosable. The menu-bar panel also shows
a red `stalled` chip per track while the meeting is still running.

See gotcha #2 and invariant #1.

## Build

```bash
scripts/build-native-app.sh     # swift build -c release, assemble + sign macos/dist/CXNotes.app
scripts/build-and-install.sh    # the above, then install to /Applications and verify
```

The bundle recipe is `macos/Resources/Info.plist` (LSUIElement, every usage
string) and `macos/Resources/CXNotes.entitlements` (hardened runtime: audio
input, calendars, Apple Events). `build-and-install.sh` refuses to run while
sox is capturing and checks dependencies under launchd's bare PATH
(`CXNotes --check-dependencies`, gotcha #14).

## Re-summarise Existing Recordings

```bash
npm run summaryonly    # Runs summarise-only.js on existing session directories
```
