import Foundation
import CXNotesCapture
import CXNotesApp

// The helper flags first: `--calendar-helper` keeps the Node MCP server
// working under the app's own Calendar grant (gotchas #7/#8), and every
// documented diagnostic (`--sck-audio-capture --check`, `--probe`, `--ocr`…)
// still exists.
if let code = CaptureCLI.dispatch(CommandLine.arguments) { exit(code) }

if CommandLine.arguments.dropFirst().first == "--check-dependencies" {
    exit(MainActor.assumeIsolated { CXNotesMain.checkDependenciesCLI() })
}

MainActor.assumeIsolated { CXNotesMain.run() }
