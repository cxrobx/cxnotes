# CXNotes

A macOS menu-bar app that records meetings, transcribes them locally, and writes
speaker-aware notes into an Obsidian vault.

![CXNotes recording dual tracks locally, transcribing, summarizing, and filing into Obsidian — app replica, seeded demo data](docs/media/cxnotes-demo.gif)

<sub>App replica with seeded demo data. [Watch the full 40-second overview with sound](https://cxventures.io/products/cxnotes).</sub>

Everything that touches audio happens on the machine. Recording is local,
transcription is local, and the only text that leaves is whatever you send to a
summarisation CLI you have already installed and logged into yourself.

Source available under the [Business Source License 1.1](LICENSE): free for personal
use and for use inside your own organisation, Apache-2.0 from 2030-09-30.

---

## What it does

Click the menu-bar icon and it captures two separate audio tracks: everything
coming out of your speakers (the other people on the call) and everything going
into your microphone (you). Keeping them apart is the whole trick — it is what
lets the notes say who said what, without any speaker-diarisation guesswork.

When you stop, it transcribes both tracks, interleaves them into one timestamped
transcript labelled `Remote:` and `Me:`, and asks a local or CLI-based model for
structured notes. The result is filed into the right folder of your vault.

```
  ┌─ system audio ──► ScreenCaptureKit ──► system.wav ──┐
  │                                                     │
  │                                                     ├──► merged transcript ──► notes.md ──► vault
  └─ microphone ────► sox ─────────────────► mic.wav ───┘
                                             ▲
                                    Parakeet or whisper.cpp,
                                     both entirely on-device
```

### Beyond the basic loop

- **Launch on startup.** The installed app opens in the menu bar when you sign
  in after a restart. Enabled by default; turn it off in **Settings → General**
  and click **Save Changes**. If macOS asks for approval, allow CXNotes in
  **System Settings → General → Login Items**.
- **Calendar-aware.** Reads upcoming meetings from CXMail's store or macOS
  EventKit, offers a one-click record with the title, attendees and agenda
  already filled in, and lists what is coming up in the tray menu.
- **Live markers.** `⌘⇧M` timestamps a moment while you are recording. Flagged
  moments get their own section in the summary.
- **Auto-filing.** Notes are routed to a vault folder by a deterministic scorer,
  falling back to the model, falling back to a triage prompt, falling back to a
  catch-all. A note is never lost to a filing failure.
- **Silence auto-stop.** Judges silence per-track, so one dead capture cannot
  keep a finished meeting recording for hours. Always prompts; never stops
  silently.
- **Provider fallback.** Codex → Claude → Ollama, configurable, with a guard
  that catches usage-limit and bad-model refusals which the CLIs print to stdout
  with a zero exit code.
- **An MCP server** (`mcp/`) that can prepare meetings ahead of time with the app
  closed, handing off through the filesystem.

## Requirements

| | |
|---|---|
| macOS | 13 Ventura or newer (ScreenCaptureKit) |
| Xcode / Command Line Tools | builds the native app (`swift`) |
| Node.js | 20+, only for the MCP server, the Watch receiver and the JS tests (24+ for the suite) |
| Homebrew | for sox, uv and cmake |
| sox | required: records the microphone and checks tracks for silence |
| A transcriber | Parakeet via `uv` (default), or whisper.cpp (optional fallback) |
| A summariser | one of `codex`, `claude`, or `ollama` |

No BlackHole or other virtual audio driver: system audio is ScreenCaptureKit only.

Apple Silicon is strongly preferred — transcription runs several times faster
than real time on it.

## Install

```bash
./setup.sh                      # sox, cmake, whisper.cpp + model, Parakeet, builds the app
scripts/build-and-install.sh    # bundle, sign, install to /Applications, launch
```

`setup.sh` is idempotent — re-running it after a partial or failed install is
safe. The minimum to record and transcribe is sox plus `uv`; whisper.cpp is
only the fallback transcriber, so a machine with `uv` does not need it.

CXNotes is a native Swift menu-bar app (no Electron). Settings live where they
always have, in `~/Library/Application Support/CXNotes/config.json`, so an
install that ran the earlier Electron build keeps every setting, including its
vault profile and filing rules.

Then install **one** summariser:

```bash
npm install -g @openai/codex               # OpenAI subscription
npm install -g @anthropic-ai/claude-code   # Anthropic subscription
brew install ollama && ollama pull qwen3.5:4b  # free, never leaves the machine
```

On a machine short on memory, `llama3.2:3b` (about 2.6 GB against about 4 GB) also works as the Ollama model. It is faster but weaker: in testing it mixed up which speaker made which commitment.

## Using it

**Left-click** the menu-bar icon for the panel — start/stop, the next meeting,
live levels, per-track health, markers, and recent notes with where they were
filed. **Right-click** for the full menu.

While recording, the menu bar shows elapsed time and a live level meter per
track. A track that stops producing audio turns red *during* the meeting rather
than being discovered afterwards.

### What you get

```
recordings/2026-08-07_14-23-45_session/
  manifest.json         session metadata, track health, filing decision
  system.wav  mic.wav   the two raw tracks
  markers.json          moments you flagged
  meeting-skeleton.md   your own live notes, if a calendar event seeded it

processed/2026-08-07_14-23-45_session/
  system_transcript.txt  mic_transcript.txt
  merged_transcript.txt  speaker-labelled and timestamped
  notes.md               the summary, also exported to the vault
```

### Filing and naming to your own vault

Out of the box a note is exported as `<Who|Topic> <MM.DD.YY>.md` and filed by
the summariser's best guess, into `Inbox/` when it is unsure, or into
`Meetings/` when there is nothing to go on. CXNotes ships with no folders,
clients or names of its own. Everything that is true of only your vault goes in
two settings, in `~/Library/Application Support/CXNotes/config.json` (quit the
app before editing; it reads them at start-up):

```json
{
  "vaultFilingRules": [
    { "id": "acme", "destination": "Projects/Clients/Acme/Meetings",
      "keywords": ["acme", "acme consulting"], "people": ["dominic"] }
  ],
  "vaultProfile": {
    "selfNames": ["alex", "alex doe"],
    "filingStopwords": ["alex"],
    "categoryByDestination": [
      { "folder": "Projects/Clients/Acme/Meetings", "code": "ACM" }
    ],
    "categoryByContent": [
      { "code": "BD", "keywords": ["business development", "biz dev"] }
    ],
    "discoveryGroups": [
      { "parent": "Projects/Clients", "subdirs": ["Meetings", "Calls"] }
    ]
  }
}
```

- `vaultFilingRules`: a keyword or person that points a note at a folder.
- `selfNames`: you, so your own name never takes up room in a filename.
- `filingStopwords`: words in every filename that say nothing about where a
  note belongs, usually your first name.
- `categoryByDestination`: the short code a folder stamps on a filename
  (`ACM Dominic 09.08.26.md`). The longest matching folder wins.
- `categoryByContent`: codes a note in an uncoded folder can earn from its
  title or attendees. First match wins, so list specific codes first.
- `discoveryGroups`: parent folders whose children are filing destinations
  without a rule each, so a new client is just a new folder.

Every field is optional, and a malformed entry is ignored rather than breaking
an export.

## Development

```bash
swift test --package-path macos     # the app: XCTest, every JS test ported
scripts/build-native-app.sh         # signed macos/dist/CXNotes.app
npm install && npm test             # British-English gate (JS + Swift), Node suites
npm run summaryonly <transcript>    # re-summarise without re-transcribing
npm run mcp:check                   # diagnose the MCP server's calendar permissions
```

The capture modules double as diagnostics on the app binary:
`CXNotes --sck-audio-capture --check`, `--sck-audio-capture <out.wav> --filter-shape including`,
`--sck-slide-capture --probe`, `--call-audio-tap --request-access`,
`--calendar-helper upcoming --window-minutes 120`.

### Layout

| Path | |
|---|---|
| `macos/Sources/CXNotesApp` | The app shell: coordinator (the old main.js), status item, panel, prompts, settings window |
| `macos/Sources/CXNotesCapture` | ScreenCaptureKit audio, slide keyframes, the call tap, EventKit — in-process |
| `macos/Sources/CXNotesRecording` | Recorder, level/signal/silence watchers, capture probe, startup watchdog |
| `macos/Sources/CXNotesProcessing` | Transcription, merge, companion check, summarisation, naming and export |
| `macos/Sources/CXNotesFiling` | Vault auto-filing, calendar sources, banner logic, menus, settings schema |
| `macos/Sources/CXNotesKit` | Paths, settings store, binary resolution, process registry, WAV, vault, providers |
| `mcp/` | Standalone MCP server — stdio only, calls the app's `--calendar-helper` |
| `services/`, `shared/`, `utils/` | The JS modules the MCP server and the Watch receiver still import |
| `watch/` | The Apple Watch / iPhone capture app and its receiver docs |
| `scripts/` | Build, install, maintenance and one-off tooling |

Most of the logic is deliberately pure and injectable so it can be tested
without launching the app; the AppKit layer is meant to be thin.

### Before changing anything

Read `.claude/rules/architecture.md` and `.claude/rules/gotchas.md` (short
digests; the full text of each entry is in `docs/architecture.md` and
`docs/gotchas.md`). They hold the invariants that are not obvious from the code
and the failures that have already cost someone a debugging session — silent ScreenCaptureKit zero-fill,
orphaned sox processes starving the microphone, a Dock-launched app having no
Homebrew on its PATH, and a CSS mistake that makes a broken pane look *better*
than a correct one.

## Troubleshooting

| Symptom | Look at |
|---|---|
| System track silent, correct file size | gotchas #5 — ScreenCaptureKit zero-fill has two distinct causes |
| Both tracks silent | gotchas #6 — usually two independent failures stacked |
| Microphone silent on a new recording | gotchas #4 — orphaned sox from a previous crash |
| Dependencies "missing" that are installed | gotchas #14 — a Dock-launched app has a minimal PATH |
| Notes contain a provider error instead of a summary | gotchas #12 — re-summarise, do not re-transcribe |
| Calendar meetings not appearing | gotchas #9 — CXMail store shape and confidence threshold |

## Privacy

Audio never leaves the machine. Recording, transcription and merging are all
local, and transcripts are deleted on your retention schedule while notes are
kept indefinitely.

Summarisation is the one step that may involve a network call, and only through
a CLI you installed and authenticated yourself — your account, your terms.
Choosing Ollama keeps that step local too, at which point nothing leaves the
machine at any stage.
