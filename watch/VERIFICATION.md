# Prototype verification — 16 November 2026

## Passed

- Full CXNotes Node suite: **898 tests, zero failures or skips**. Includes eight
  receiver/processor tests for retry idempotency, content checks, bounded uploads,
  restart recovery, staging cleanup, strict-local provider settings, and shutdown.
- Shared Swift store suite: **4 tests, zero failures**. Relaunch persistence,
  checksummed imports, duplicate receipt preserving upload state, conflicts,
  interrupted capture state, and HTTPS endpoint validation.
- Companion UI acceptance: **passed on iPhone 18 Pro and iPhone Duo simulators**.
  Opens a saved offline recording, checks pending upload, returns to the inbox,
  opens Settings, rejects a non-HTTPS receiver URL, and dismisses the sheet.
  The Duo locator uses its native adaptive-toolbar BackButton; the ordinary
  iPhone uses its native navigation bar. All assertions are preserved.
- iOS design pre-flight passed. Companion inbox inspected in system light/dark
  appearances and at XXXL text size.
- Full generic and device-specific builds: **passed**, including the Watch app
  and WidgetKit extension. Generic signing alone did not cover the target
  devices; after explicit user approval, device-specific automatic signing
  produced profiles verified to contain the actual Duo and Ultra 2 IDs. Deep
  strict signature validation passed. Temporary laptop build jobs were unloaded.
- The Ultra 2 is paired with both Macs. The mini reports a live connection,
  watchOS 27.3, Developer Mode enabled and preparedness state 7. UI access became
  available after unlocking the mini through Remote Desktop.
- **Installed and launched on the physical Duo and Ultra 2**, confirmed by
  devicectl installation and launch results.
- **Real hardware end-to-end recording: passed.** The user stopped a 35.07-second
  recording. Its 248,042-byte AAC file decodes to 35.157 seconds including encoder
  padding. The Watch receipt says onPhone, the phone receipt says uploaded, and
  the Mac job says complete. All three agree on SHA-256 and byte count.
  Transcript, summary, and configured vault Inbox export all exist.
- Earlier synthetic processing also passed: speech → AAC → ffmpeg WAV → local
  Parakeet transcript → existing CXNotes summary provider. Vault export was
  disabled for the synthetic exercise. Existing auto-provider order fell back
  from an incompatible Codex CLI argument to Claude successfully.
- Receiver is running on loopback **127.0.0.1:8931**, published only through
  existing tailnet HTTPS Serve on port 8931. Both health endpoints return 200
  with the expected service identity. Its port is exempted from dev-reaper.
- Automatic startup installed as the user's `com.cx.cxnotes-watch-receiver`
  LaunchAgent, with RunAtLoad, KeepAlive and a 15-second restart throttle. The
  mini's automatic login setting is enabled. A login-context write probe passed
  for the configured vault and removed its temporary hidden file immediately.
- Crash recovery verified against the running idle service: SIGKILL caused a new
  receiver PID to start, HTTPS health returned 200, and saved recording metadata
  stayed byte-identical. Real-process regression tests also verify that the OS
  lock survives exec, prevents duplicate writers and releases on SIGKILL without
  deleting retained audio. No full-machine reboot was performed for this check.

## Still required before relying on long conversations

- A 30–60-minute recording with the wrist lowered and after returning to the
  watch face. Measure playable duration, gaps, battery use and microphone quality.
- Real phone/call interruptions, prolonged disconnection followed by delivery,
  and abrupt process termination recovery. These have mechanical failure-path
  coverage but not a full hardware acceptance sweep.
- No Watch simulator runtime is installed. Short real-device capture and
  transfer have been verified; long-duration and battery behaviour require hardware.

No App Store/TestFlight publication or automatic agent actions were performed.

## Matching app icon update

- iPhone and Watch AppIcon catalogs compile in the signed device build. Both
  built bundles contain Assets.car and CFBundlePrimaryIcon naming AppIcon.
- Both source images are opaque RGB, 1024×1024. The recording-card mark fits
  the circular Watch crop and was inspected at launcher sizes. The desktop
  icon generator still reproduces the committed desktop PNG byte-for-byte
  after decoding to RGBA.
- Swift views and recording/transfer logic are unchanged. An additional Duo
  UI rerun was queued behind another session's long simulator run, then cancelled;
  validation for this asset-only update uses the signed asset compilation and
  rendered artwork rather than claiming a new UI-suite pass.
- Installed the icon update in place on the Duo and Ultra 2 on 17 November,
  after the user confirmed the Watch was awake, unlocked and not recording.
  CoreDevice returned the actual installed icon for each app with
  `Is Placeholder: false`; both rendered icons were visually inspected.
  Both existing Watch audio files and their metadata remain present with the
  same sizes and modification times. The receiver HTTPS health remains 200.

## Delivery diagnostics — 17 November 2026

- All 902 Node tests and six Swift persistence tests pass. Coverage includes old
  sidecars without diagnostics, duplicate receipt preserving handoff/retry history,
  invalid and oversized optional telemetry, the privacy allowlist, failed stages,
  bounded stage history, and actual process lock/restart behaviour. The service
  test now validates the timestamped JSON startup event and still checks the
  loopback health endpoint and SIGKILL recovery.
- The signed iPhone + Watch + complication build succeeded on the mini. Its
  initially selected cached wildcard profile omitted the Ultra 2. Reused the
  valid profile from the successful icon installation, which already includes
  both devices and the mini's signing certificate, to re-sign the built bundles
  while preserving entitlements. Strict deep signature verification passed.
  No device registration, new certificate or developer-account change was needed.
- Installed the corrected bundles in place on the Duo and Ultra 2 and launched
  both normally. Both original audio files remain on each device with their
  original sizes and audio modification times. Existing phone sidecars are also
  unchanged. No recording was initiated by verification.
- Gracefully restarted the idle mini receiver. Its live log now has timestamped,
  UUID-correlated JSON events. Re-uploading a retained completed capture with the
  same ID/checksum returned HTTP 200 and `upload_duplicate`, without changing its
  metadata or reprocessing it; its transcript and summary still return complete.
- The regression suite proves the handoff header and staged processor in an
  isolated receiver. A new hardware recording has not yet exercised the updated
  Watch → phone → Mac timeline end to end. Old missing handoff times stay unknown.
