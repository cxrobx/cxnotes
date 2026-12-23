# Porting brief — Electron → native Swift

The working brief the module ports were done against. Kept as the record of the rules every port followed.

## Context (shared by four parallel porting agents)

CXNotes is a privacy-first macOS menu-bar meeting recorder, currently an Electron app (main.js + services/*.js + renderer/ + four Swift helper executables in native/). It is being ported to a pure Swift native app in `macos/` (a SwiftPM package, macOS 13+, swift-tools 5.10 → Swift 5 language mode, XCTest). You are one of four agents porting modules in parallel, each in your own git worktree, each owning DISJOINT directories.

**Read first, before designing:** `.claude/rules/architecture.md` and `.claude/rules/gotchas.md` (always-loaded digests), then the full entries in `docs/architecture.md` / `docs/gotchas.md` that touch your modules. These invariants and gotchas encode lost meetings; preserve every one that applies to your code and cite them in comments the way the JS does (`invariant #N`, `gotcha #N`).

**The foundation already exists** — read every file in `macos/Sources/CXNotesKit/` before writing code and USE it, do not duplicate it:
- `JSONValue` (+ `JSONFile`, `AtomicFile`) — manifests, config and events are loose JSON that must round-trip unknown keys.
- `AppPaths` (frozen `~/Library/Application Support/CXNotes`, handoff dirs, models dir, cxmail DB path…), `join()`, `FS` helpers.
- `SettingsStore` — electron-store compatible `config.json`; `has()` = stored only; defaults = old main.js defaults.
- `BinaryResolver` (invariant #20: never spawn by bare name; `childEnvironment()` widens PATH for children).
- `ProcessRegistry` / `ManagedProcess` / `ProcessRunner` (invariants #3/#21: every child registered; quit drains).
- `FileLog` (`cxlog.info/warn/error`), `WAVHeader`/`WAVWriter`/`PCM`, `VaultLocator`, `VaultProfile` (+ `resolveCollision`), `LLMProviders`/`LLMOptions`, `Markers`.
- `CaptureHelpers` protocol: the four former helper executables now run IN-PROCESS but keep their exact CLI contract — same argument list, same stdout/stderr lines, same exit codes (`CaptureHelperKind`). Recording code calls `helpers.start(.sckAudio, arguments: [...], io: HelperIO(...))` exactly as the JS spawned the binary.

**Rules**
- Port faithfully from the JS, function by function, keeping names recognisable (camelCase Swift equivalents), constants identical, and the explanatory comments that carry WHY (trim boilerplate). Behaviour parity beats Swift idiom. Where JS takes injected fs/timers/spawn for tests, take injectable closures/protocols in Swift.
- Port the JS tests too: for every `*.test.js` of a module you port, write XCTest cases covering the same assertions (all of them where practical; at minimum every invariant/gotcha-pinned case). Tests that used real sox/ffmpeg may use them if installed (`BinaryResolver().resolve("sox")`), skipping with `XCTSkip` otherwise.
- British English in all identifiers, comments, strings (summarise, organisation, colour, behaviour, normalise…). The repo enforces it with `scripts/check-british-english.js` — run `node scripts/check-british-english.js` before finishing (it scans the repo; make sure your Swift files pass; if the script doesn't scan .swift, still comply).
- PUBLIC repo (BSL 1.1): never put real client, contact or personal names in code, tests or docs. Use invented fixture names (see `services/vaultProfile.fixture.js` for the house style).
- Only edit files under YOUR directories (listed below). Do NOT edit `macos/Sources/CXNotesKit/`, `macos/Package.swift`, other targets, or any JS. If you genuinely need something from Kit that is missing, add a small internal helper inside your own target and list it in your final report as "suggested for Kit".
- Delete your target's placeholder `_Module.swift` and `PlaceholderTests.swift` once real files exist.
- Build and test ONLY your target from `macos/`: `swift build --target <YourTarget>` and `swift test --filter <YourTarget>Tests`. Everything must compile warning-light and all your tests must pass. Use Swift 5 mode; mark cross-thread classes `@unchecked Sendable` with a lock rather than fighting strict concurrency.
- Public API: make types and functions the app shell will call `public`. Document the public surface briefly at the top of each file.
- Commit your work on your worktree's branch in logical commits (end each message with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`). Stage only your files. Do not push.
- Final report (your last message): branch name + HEAD SHA, files created, which JS functions/tests were ported, what was NOT ported and why (parity gaps), any behaviour you had to change, test count + pass/fail output summary, and the public API the app shell (main.js port) should call — list the key types/methods with signatures. Keep it under ~120 lines.
