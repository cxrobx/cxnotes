import XCTest
import SwiftUI
@testable import CXNotesApp

/// Opt-in render of the pre-record prompt in its real window:
///   CXNOTES_PRERECORD_PNG=/path/out.png swift test --filter PreRecordRenderTests
@MainActor
final class PreRecordRenderTests: XCTestCase {
    func testRenderPreRecord() throws {
        guard let out = ProcessInfo.processInfo.environment["CXNOTES_PRERECORD_PNG"] else {
            throw XCTSkip("Set CXNOTES_PRERECORD_PNG to render the prompt")
        }
        let p = FloatingPanel(size: NSSize(width: 380, height: 300), activating: true) {
            PreRecordView(draft: MeetingContextDraft(title: "Weekly sync", participants: "Alex Doe", agenda: ""),
                          alphas: .from(transparency: nil), start: { _ in }, cancel: {})
        }
        if let host = p.contentView?.subviews.first { host.layoutSubtreeIfNeeded(); p.setContentSize(host.fittingSize) }
        p.orderFront(nil)
        defer { p.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let v = try XCTUnwrap(p.contentView)
        let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out))
    }
}
