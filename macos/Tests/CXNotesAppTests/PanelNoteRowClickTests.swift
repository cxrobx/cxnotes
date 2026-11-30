import XCTest
import SwiftUI
@testable import CXNotesApp

/// The ⋯ on a recent note must open its menu, not the note. A row-wide tap
/// gesture used to win every click, so ⋯ opened Obsidian instead. Real
/// window, real mouse events through `sendEvent`, scanned down two columns.
@MainActor
final class PanelNoteRowClickTests: XCTestCase {
    private func click(_ p: NSWindow, at pt: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: p.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            p.sendEvent(e)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }

    func testTheEllipsisOpensTheMenuAndTheTitleOpensTheNote() throws {
        let model = PanelModel()
        var s = PanelState()
        s.recentNotes = [.init(title: "Weekly sync", path: "/vault/Meetings/Weekly 11.30.26.md", sessionDir: "/rec/s1",
                               destination: "Meetings", needsTriage: false, summaryFailed: nil, canResummarise: false, when: "today")]
        model.state = s
        var opened = 0, menus = 0
        model.actions.openPath = { _ in opened += 1 }
        model.actions.noteMenu = { _ in menus += 1 }
        let p = FloatingPanel(size: NSSize(width: 340, height: 460), activating: true) { MenubarPanelView(model: model) }
        p.orderFront(nil)
        defer { p.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        // ⋯ column: the right edge inside the 12 pt padding.
        var ellipsisHit = false
        for y in stride(from: 10.0, to: 450.0, by: 4.0) {
            let (o, m) = (opened, menus)
            click(p, at: NSPoint(x: 340 - 12 - 13, y: y))
            if menus > m { ellipsisHit = true; XCTAssertEqual(opened, o, "a ⋯ click at y=\(y) also opened the note") }
            XCTAssertEqual(opened, o, "a click in the ⋯ column at y=\(y) opened the note")
        }
        XCTAssertTrue(ellipsisHit, "no click in the ⋯ column opened the menu")

        // Title column opens the note and never the menu.
        let menusBefore = menus
        for y in stride(from: 10.0, to: 450.0, by: 4.0) { click(p, at: NSPoint(x: 80, y: y)) }
        XCTAssertGreaterThan(opened, 0, "clicking the note title did not open it")
        XCTAssertEqual(menus, menusBefore)
    }
}
