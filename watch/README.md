# CXNotes for Apple Watch — prototype

Tap **Record** on the watch face to open CXNotes and begin recording. The first
use asks for microphone access. Subsequent taps during a recording reopen its
controls; they do not create another recording or stop the current one. Use
**Stop & save** in the app to finish. Opening the app normally does not start
the microphone.

This is a manually initiated recorder, not passive listening. No workout,
location session, or silent audio is used to keep it alive. `AVAudioSession`
uses the recording category with the audio background mode. **A real Ultra 2
screen-off recording test is required before relying on it.** Simulator and
compiler checks cannot prove battery use or background recording duration.

## Project

Open `CXNotesWatch.xcodeproj`, or regenerate it with `xcodegen generate`.

- `CXNotesPhone`: SwiftUI iPhone inbox, playback, share audio, receiver settings,
  durable WatchConnectivity import, background HTTPS upload.
- `CXNotesWatch`: watch recorder with persisted metadata, interruption handling,
  best-effort recovery after termination, and queued file transfers.
- `CXNotesRecord`: WidgetKit launcher for circular, corner, inline, and
  rectangular watch-face slots, plus the Smart Stack where supported.
- `Core`: shared atomic file store and streaming checksums; tested using SwiftPM.

The three bundle identifiers are under `io.cxventures.cxnoteswatch`, signed with
the existing development team. No inference key is in the app. The watch works
offline; a paired iPhone running the companion is needed to reach the Mac.

## Receiver

From the CXNotes repository root:

```sh
npm ci
npm run watch:receiver
```

The receiver binds **127.0.0.1:8931**. Publish only through the existing tailnet:

```sh
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --bg --https=8931 8931
```

The phone's default receiver is
`https://cxs-mac-mini.tailbff47a.ts.net:8931`. Keep Tailscale connected on the
phone; Test connection checks the receiver identity. Only HTTPS `.ts.net`
origins are accepted. The listener has no application login: the mini's
existing Tailscale device ACLs are its access boundary. **Do not expose it
publicly or enable Funnel.** Nothing in this prototype changes those ACLs.

`CXNOTES_WATCH_ROOT` overrides storage, and `CXNOTES_WATCH_PORT` overrides the
loopback port. The default is
`~/Library/Application Support/CXNotes/watch-captures/`. A `.receiver.lock`
prevents concurrent receiver processes; after an unclean exit, check the old
PID is dead before removing that lock. SIGINT/SIGTERM stops accepting work and
finishes the active job. Queued work resumes on the next start.

Stop serving when finished:

```sh
/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --https=8931 off
```

For an always-on installation, put the receiver in an approved user LaunchAgent
and exempt its port from dev-reaper. This prototype does not silently install a
persistent service or publish an endpoint.

## What happens to audio

1. The watch records mono AAC at 24 kHz / 48 kbps. Stop finalises the M4A, then
   persists its byte count and SHA-256. Interruption saves the captured portion
   and marks it interrupted; it does not silently restart the microphone.
2. WatchConnectivity queues the file without requiring a reachable phone at
   that moment. The phone copies the temporary URL **before** returning from
   the WC delegate, verifies size/hash, and persists it before acknowledging.
3. The iPhone uses a background URLSession file upload. Network recovery and
   app activation resume pending uploads. A failed upload remains retryable in
   the inbox; force-quitting the iPhone app may defer background work until it
   is opened again.
4. The receiver streams into a staging folder, checks media header/size/hash,
   then atomically publishes the capture folder before acknowledging it.
   Repeated UUID + checksum uploads reuse the same capture; conflicting audio
   is rejected. Limits: two concurrent uploads, 128 MiB per file, 2 GiB total
   accepted original audio, one processing worker. WAVs, transcripts, and
   summaries add storage beyond the original-audio cap. Restart discards only
   unacknowledged staging folders.
5. ffmpeg makes a mono 16 kHz WAV. Existing CXNotes Parakeet/Whisper transcription
   and summarisation run with the desktop's saved provider/model/strict-local
   settings. Notes export conservatively to the configured vault's **Inbox**;
   a deliberately cleared vault stays cleared. No voices are assigned invented
   names. A single room mic does not provide diarisation in this prototype.
6. The phone distinguishes **Saved on Mac** from processing completion. Open a
   recording to check the result, read the transcript/summary, or retry a failed
   processing job. No automatic tasks or agent actions run from the transcript.

Audio is **never automatically deleted** from watch, phone, or Mac. This avoids
data loss during the prototype, but storage needs monitoring. Recovery of an
M4A after an abrupt OS/process termination is best-effort: if it cannot be
opened, the original remains and the UI says it needs recovery.

## Verification

```sh
swift test --scratch-path /tmp/cxnotes-watch-spm
# from CXNotes root:
npm test
```

Swift tests cover relaunch persistence, interruption state, corrupted transfers,
ID conflicts, duplicate receipt preserving upload state, and endpoint checks.
Node tests cover acknowledgements, duplicate uploads, corruption, storage caps,
restart recovery, explicit retries, serial processing, graceful shutdown, and
strict-local provider/vault settings. `CXNotesPhoneUITests` has a synthetic
offline inbox fixture; its launch flag disables real connectivity and uploads.

Hardware acceptance (still required): install the companion and watch app,
open once to grant microphone access, add **CXNotes → Record** in the watch
face's complication editor, tap it, speak a known phrase, lower your wrist and
return to the watch face for 30–60 minutes, then stop. Check playback, elapsed
audio duration, battery use, interruptions, phone transfer with Bluetooth
temporarily unavailable, and eventual arrival on the mini. Repeat a complication
tap during recording and verify it only reopens controls.
