import XCTest
import SwiftUI
@testable import CXNotesApp

/// Renders the recording panel to a PNG for a look by eye. Opt-in:
///   CXNOTES_PANEL_PNG=/path/out.png swift test --filter PanelRenderSnapshotTests
@MainActor
final class PanelRenderSnapshotTests: XCTestCase {
    func testRenderRecordingPanel() throws {
        guard let out = ProcessInfo.processInfo.environment["CXNOTES_PANEL_PNG"] else {
            throw XCTSkip("Set CXNOTES_PANEL_PNG to render the panel")
        }
        let model = PanelModel()
        var s = PanelState()
        let bars = (0..<40).map { 0.2 + 0.6 * abs(sin(Double($0) / 3)) }
        if ProcessInfo.processInfo.environment["CXNOTES_PANEL_IDLE"] != "1" {
        s.recording = .init(mode: "dual", durationMs: 754_000, title: "Weekly sync", participants: "Alex Doe, Sam Roe",
                            tracks: [.init(id: "system", label: "Remote", level: 0.5, history: bars, health: "live", signal: "ok"),
                                     .init(id: "mic", label: "Me", level: 0.4, history: bars.reversed(), health: "live", signal: "ok")],
                            systemSignalDead: false, captureVerdict: "alive", silenceEnabled: true, silenceMinutes: 5,
                            silencePrompting: false)
        } else {
            s.recentNotes = [.init(title: "Weekly sync", path: "/v/a.md", sessionDir: "/r/s", destination: "Meetings",
                                   needsTriage: false, summaryFailed: nil, canResummarise: false, when: "today")]
        }
        model.state = s
        // The real window and the real sizing path (AppKitUI.fitPanel).
        let p = FloatingPanel(size: NSSize(width: 340, height: 460), activating: true) { MenubarPanelView(model: model) }
        let host = try XCTUnwrap(p.contentView?.subviews.first)
        host.layoutSubtreeIfNeeded()
        print("[panel] fittingSize = \(host.fittingSize)")
        p.fitHeight(host.fittingSize.height)
        p.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let v = try XCTUnwrap(p.contentView)
        v.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
        print("[panel] frame = \(p.frame)")
        p.orderOut(nil)
    }

    /// The auto-stop prompt:
    ///   CXNOTES_PROMPT_PNG=/path/out.png swift test --filter PanelRenderSnapshotTests
    func testRenderAutoStopPrompt() throws {
        guard let out = ProcessInfo.processInfo.environment["CXNOTES_PROMPT_PNG"] else {
            throw XCTSkip("Set CXNOTES_PROMPT_PNG to render the auto-stop prompt")
        }
        let long = ProcessInfo.processInfo.environment["CXNOTES_PROMPT_LONG"] == "1"
        let p = FloatingPanel(size: NSSize(width: 480, height: 150)) {
            SilencePromptView(reason: long ? .longRecording(hours: 3) : .silence(minutes: 5), graceSeconds: 60,
                              alphas: .from(transparency: 0), keep: {}, stopNow: {})
        }
        let host = try XCTUnwrap(p.contentView?.subviews.first)
        host.layoutSubtreeIfNeeded()
        p.setContentSize(host.fittingSize)
        p.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let v = try XCTUnwrap(p.contentView)
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
        p.orderOut(nil)
    }
}
