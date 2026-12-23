import XCTest
import AppKit
@testable import CXNotesApp
import CXNotesKit

/// Opens the REAL panel and settings window — real `AppKitUI`, real
/// `Coordinator`, real `AppBackend` over a scratch settings file — and keeps
/// them on screen so they can be driven through the accessibility tree.
///
/// Opt-in and interactive by design (a click-through, not an assertion run):
///   CXNOTES_UI_HARNESS=<seconds> CXNOTES_UI_HOME=<scratch home> swift test --filter UIHarnessTests
/// The scratch home's config.json decides what the windows show. The status
/// item is not used: the panel is placed by the off-screen-anchor fallback
/// (gotcha #10), which is exactly the auto-hidden-menu-bar case.
@MainActor
final class UIHarnessTests: XCTestCase {
    func testOpenPanelAndSettingsForAClickThrough() async throws {
        guard let seconds = Double(ProcessInfo.processInfo.environment["CXNOTES_UI_HARNESS"] ?? "") else {
            throw XCTSkip("Set CXNOTES_UI_HARNESS=<seconds> to open the real windows")
        }
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["CXNOTES_UI_HOME"], "CXNOTES_UI_HOME is required")
        let store = SettingsStore(path: join(home, "Library", "Application Support", "CXNotes", "config.json"),
                                  paths: AppPaths(home: home))
        NSApplication.shared.setActivationPolicy(.accessory)
        let ui = AppKitUI()
        let coordinator = Coordinator(environment: .live(ui: ui, store: store))
        let backend = AppBackend(coordinator: coordinator)
        ui.coordinator = coordinator
        ui.backend = backend
        ui.applyGlass(store.double("windowTransparency") ?? SettingsStore.transparencyDefault)

        coordinator.showMenubarPanel()
        coordinator.openSettingsWindow()
        print("[ui-harness] pid \(ProcessInfo.processInfo.processIdentifier) — panel and settings open for \(Int(seconds)) s")
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            Self.pumpEvents(for: 0.05)
            await Task.yield()
        }
        print("[ui-harness] settings now: \(FS.readText(store.path) ?? "")")
    }

    /// Deliver AppKit events (clicks, keys, accessibility actions) without
    /// `NSApp.run()`, which an XCTest host does not call.
    nonisolated static func pumpEvents(for interval: TimeInterval) {
        MainActor.assumeIsolated {
            let until = Date().addingTimeInterval(interval)
            while let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }
}
