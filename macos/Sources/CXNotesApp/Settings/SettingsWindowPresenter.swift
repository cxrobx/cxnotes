import AppKit
import SwiftUI
import CXNotesKit

/// Shows the settings window — the native twin of main.js's
/// `createSettingsWindow()`.
///
/// Public surface: `SettingsWindowPresenter.present(backend:)`. One window at
/// a time: a second call brings the existing one forward rather than opening
/// another (the old single `settingsWindow`). Closing it unsubscribes from the
/// push channels and releases the model.
///
/// Glass (invariant #18): the content view is an `NSVisualEffectView` with the
/// WINDOW material, `.active` so it stays glass when unfocused; the SwiftUI
/// root paints the pane and chrome tints over it, and the hosting view itself
/// paints nothing.
public enum SettingsWindowPresenter {
    @MainActor private static var controller: SettingsWindowController?

    @MainActor
    public static func present(backend: SettingsBackend) {
        if let existing = controller, existing.backend === backend {
            existing.bringForward()
            return
        }
        controller?.window?.close()
        let c = SettingsWindowController(backend: backend)
        c.onClose = { controller = nil }
        controller = c
        c.bringForward()
    }

    /// The open window, if any (for the coordinator, e.g. as a dialog parent).
    @MainActor public static var window: NSWindow? { controller?.window }
}

/// Cmd-W closes even though an accessory app has no Window menu to carry it.
final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let backend: SettingsBackend
    let model: SettingsViewModel
    var onClose: (() -> Void)?
    private var started = false

    init(backend: SettingsBackend) {
        self.backend = backend
        self.model = SettingsViewModel(backend: backend)

        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "CXNotes Settings"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.minSize = NSSize(width: 760, height: 540)
        window.appearance = NSAppearance(named: .darkAqua)

        let effect = NSVisualEffectView()
        effect.material = .windowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active

        let host = NSHostingView(rootView: SettingsRootView(model: model))
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        window.contentView = effect
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func bringForward() {
        // An accessory app is never frontmost by itself, so the window would
        // open behind whatever the user was in.
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if !started {
            started = true
            Task { await model.start() }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        Task { await model.windowDidFocus() }
    }

    func windowWillClose(_ notification: Notification) {
        model.stop()
        onClose?()
    }
}
