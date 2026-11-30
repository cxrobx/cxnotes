import Foundation
import CXNotesCapture
import CXNotesKit
import CXNotesApp

// The helper flags first: `--calendar-helper` keeps the Node MCP server
// working under the app's own Calendar grant (gotchas #7/#8), and every
// documented diagnostic (`--sck-audio-capture --check`, `--probe`, `--ocr`…)
// still exists.
// The log queues its writes, so each exit flushes it first.
if let code = CaptureCLI.dispatch(CommandLine.arguments) { cxlog.flush(); exit(code) }

if CommandLine.arguments.dropFirst().first == "--check-dependencies" {
    let code = MainActor.assumeIsolated { CXNotesMain.checkDependenciesCLI() }
    cxlog.flush()
    exit(code)
}

MainActor.assumeIsolated { CXNotesMain.run() }
