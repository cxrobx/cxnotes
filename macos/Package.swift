// swift-tools-version:5.10
//
// CXNotes — native macOS menu-bar app (Swift, AppKit + SwiftUI).
//
// Targets are split by area so each compiles and tests on its own:
//   CXNotesKit         Foundation-only shared ground: paths, the settings store
//                      (electron-store compatible config.json), binary
//                      resolution (invariant #20), the process registry
//                      (invariants #3/#21), WAV I/O, vault locator/profile, LLM
//                      provider registry, markers, and the capture protocols the
//                      recorder is written against.
//   CXNotesCapture     The four former helper executables, folded in-process:
//                      ScreenCaptureKit system audio, slide keyframes, the
//                      avconferenced call tap, and EventKit.
//   CXNotesRecording   Recording orchestration: recorder, level/signal/silence
//                      watchers, capture probe, startup watchdog, stitching.
//   CXNotesProcessing  Transcription, merge, companion check, summarisation.
//   CXNotesFiling      Vault auto-filing, calendar sources, banner logic, menus.
//   CXNotesApp         The AppKit/SwiftUI shell and the coordinator (old main.js).
//   CXNotes            The executable: a thin main that dispatches CLI modes or
//                      starts NSApplication.
import PackageDescription

let package = Package(
    name: "CXNotes",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "CXNotes", targets: ["CXNotes"]),
    ],
    targets: [
        .target(name: "CXNotesKit", path: "Sources/CXNotesKit"),
        .target(name: "CXNotesCapture", dependencies: ["CXNotesKit"], path: "Sources/CXNotesCapture"),
        .target(name: "CXNotesRecording", dependencies: ["CXNotesKit"], path: "Sources/CXNotesRecording"),
        .target(name: "CXNotesProcessing", dependencies: ["CXNotesKit"], path: "Sources/CXNotesProcessing"),
        .target(
            name: "CXNotesFiling",
            dependencies: ["CXNotesKit"],
            path: "Sources/CXNotesFiling",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "CXNotesApp",
            dependencies: ["CXNotesKit", "CXNotesCapture", "CXNotesRecording", "CXNotesProcessing", "CXNotesFiling"],
            path: "Sources/CXNotesApp"
        ),
        .executableTarget(name: "CXNotes", dependencies: ["CXNotesApp"], path: "Sources/CXNotes"),

        .testTarget(name: "CXNotesKitTests", dependencies: ["CXNotesKit"], path: "Tests/CXNotesKitTests"),
        .testTarget(name: "CXNotesCaptureTests", dependencies: ["CXNotesCapture"], path: "Tests/CXNotesCaptureTests"),
        .testTarget(name: "CXNotesRecordingTests", dependencies: ["CXNotesRecording"], path: "Tests/CXNotesRecordingTests"),
        .testTarget(name: "CXNotesProcessingTests", dependencies: ["CXNotesProcessing"], path: "Tests/CXNotesProcessingTests",
                    exclude: ["Fixtures"]),
        .testTarget(name: "CXNotesFilingTests", dependencies: ["CXNotesFiling"], path: "Tests/CXNotesFilingTests"),
        .testTarget(name: "CXNotesAppTests", dependencies: ["CXNotesApp"], path: "Tests/CXNotesAppTests"),
    ]
)
