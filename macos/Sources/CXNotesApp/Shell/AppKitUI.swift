import AppKit
import SwiftUI
import UserNotifications
import CXNotesKit
import CXNotesFiling

/// The concrete `AppUI`: the status item, the menu-bar panel, the four
/// floating prompts, alerts, notifications and the NSWorkspace calls. It
/// decides nothing — every click calls one of the coordinator's guarded paths
/// (invariant #15).
@MainActor
public final class AppKitUI: NSObject, AppUI {
    weak var coordinator: Coordinator?
    var backend: SettingsBackend?

    private var statusItem: NSStatusItem?
    private var trayMenuEntries: [TrayMenuEntry] = []
    private let panelModel = PanelModel()
    private var panel: FloatingPanel?
    private var banner: FloatingPanel?
    private var preRecord: FloatingPanel?
    private var silence: FloatingPanel?
    private var filing: FloatingPanel?
    private let hotKey = MarkerHotKey()
    private var alphas = GlassAlphas.from(transparency: nil)
    private var notificationsAuthorised = false

    public override init() { super.init() }

    // MARK: Status item

    /// Put the status item in the menu bar. Left-click toggles the panel;
    /// right-click pops the full menu. The menu is deliberately NOT attached
    /// (`statusItem.menu`) — that would swallow the left-click, as Electron's
    /// `setContextMenu()` did.
    func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Self.trayIcon()
            button.imagePosition = .imageLeading
            button.toolTip = "CXNotes"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    /// Pencil glyph, template mode so macOS tints it for light/dark menu bars.
    static func trayIcon() -> NSImage? {
        if let path = Bundle.main.path(forResource: "trayIconTemplate", ofType: "png"), let img = NSImage(contentsOfFile: path) {
            img.isTemplate = true
            img.size = NSSize(width: 18, height: 18)
            return img
        }
        let img = NSImage(systemSymbolName: "pencil.line", accessibilityDescription: "CXNotes")
        img?.isTemplate = true
        return img
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let coordinator else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            coordinator.closeMenubarPanel()
            popUpTrayMenu()
        } else {
            coordinator.toggleMenubarPanel()
        }
    }

    private func popUpTrayMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in trayMenuEntries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .item(let label, let enabled, let action, let accelerator):
                let mi = NSMenuItem(title: label, action: action == nil ? nil : #selector(trayItemChosen(_:)), keyEquivalent: "")
                mi.target = self
                mi.isEnabled = enabled
                mi.representedObject = action.map { TrayActionBox($0) }
                if accelerator == Coordinator.markerShortcut {
                    mi.keyEquivalent = "m"
                    mi.keyEquivalentModifierMask = [.command, .shift]
                }
                menu.addItem(mi)
            }
        }
        // Attach only for the duration of this click, then detach again.
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func trayItemChosen(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? TrayActionBox, let coordinator else { return }
        Task { @MainActor in await coordinator.performTrayAction(box.action) }
    }

    public func setTrayTitle(_ title: String) {
        statusItem?.button?.title = title.isEmpty ? "" : " \(title)"
    }

    public func setTrayToolTip(_ tip: String) { statusItem?.button?.toolTip = tip }
    public func setTrayMenu(_ entries: [TrayMenuEntry]) { trayMenuEntries = entries }

    // MARK: Notifications + alerts

    func requestNotificationAuthorisation() {
        // UNUserNotificationCenter needs a bundle; a bare `swift run` has none.
        guard Bundle.main.bundleIdentifier != nil, AppEnvironment.runningAsApp else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in self.notificationsAuthorised = granted }
        }
    }

    public func notify(title: String, body: String, isError: Bool) {
        cxlog.info("[notification] \(title): \(body)")
        guard Bundle.main.bundleIdentifier != nil, AppEnvironment.runningAsApp else { return }
        if !notificationsAuthorised && isError {
            // Electron fell back to an error box when notifications were
            // unsupported; an error must not vanish silently.
            Task { @MainActor in _ = await self.alert(AlertSpec(style: .error, message: title, detail: body)) }
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    public func alert(_ spec: AlertSpec) async -> Int {
        let a = NSAlert()
        a.alertStyle = spec.style == .error ? .critical : (spec.style == .warning ? .warning : .informational)
        a.messageText = spec.message
        a.informativeText = spec.detail
        for b in spec.buttons { a.addButton(withTitle: b) }
        if spec.buttons.isEmpty { a.addButton(withTitle: "OK") }
        NSApp.activate(ignoringOtherApps: true)
        let response = a.runModal()
        return response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    // MARK: Panel

    public var isPanelOpen: Bool { panel?.isVisible ?? false }

    public func showPanel(_ state: PanelState) {
        panelModel.state = state
        panelModel.state.alphas = alphas
        wirePanelActions()
        let p = panel ?? makePanel()
        panel = p
        fitPanel(p)
        positionPanel(p)
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> FloatingPanel {
        let p = FloatingPanel(size: NSSize(width: 340, height: 460), activating: true) { MenubarPanelView(model: self.panelModel) }
        p.level = .popUpMenu
        p.isMovableByWindowBackground = false
        // Click-away dismissal, the macOS popover convention.
        p.onResignKey = { [weak self] in
            guard let self, self.panel?.isVisible == true else { return }
            self.coordinator?.panelDidResign()
        }
        return p
    }

    private func fitPanel(_ p: FloatingPanel) {
        if let host = p.contentView?.subviews.first {
            host.layoutSubtreeIfNeeded()
            p.fitHeight(host.fittingSize.height)
        }
    }

    /// Under the status item, validated against real screens (gotcha #10).
    private func positionPanel(_ p: FloatingPanel) {
        let anchor = statusItem?.button?.window?.frame
        let origin = PanelPlacement.origin(anchor: anchor, panelSize: p.frame.size,
                                           screens: NSScreen.screens.map(\.frame),
                                           visibleFrames: NSScreen.screens.map(\.visibleFrame),
                                           cursor: NSEvent.mouseLocation)
        p.setFrameOrigin(origin)
    }

    public func closePanel() { panel?.orderOut(nil) }

    public func pushPanel(_ state: PanelState) {
        panelModel.state = state
        panelModel.state.alphas = alphas
        if let p = panel, p.isVisible {
            let top = p.frame.maxY
            fitPanel(p)
            var f = p.frame
            f.origin.y = top - f.height
            p.setFrame(f, display: true)
        }
    }

    private func wirePanelActions() {
        guard let c = coordinator else { return }
        var a = PanelActions()
        a.start = { c.panelStartRecording() }
        a.stop = { Task { @MainActor in await c.panelStopRecording() } }
        a.recordUpcoming = { fp in Task { @MainActor in await c.panelRecordUpcoming(fp) } }
        a.addMarker = { label in c.dropMarker(label.isEmpty ? nil : label) }
        a.openPath = { target in Task { @MainActor in await c.panelOpenPath(target) } }
        a.noteMenu = { note in c.showNoteMenu(note) }
        a.resummarise = { dir in
            if let err = c.panelResummarise(dir) { c.showNotification("Re-summarise", err, isError: true) }
        }
        a.openRecordings = { Task { @MainActor in await c.panelOpenPath("recordings") } }
        a.openVault = { Task { @MainActor in await c.panelOpenPath("vault") } }
        a.openSettings = { c.closeMenubarPanel(); c.openSettingsWindow() }
        a.quit = { c.closeMenubarPanel(); AppTerminator.requestQuit() }
        panelModel.actions = a
    }

    public func showNoteMenu(_ items: [NoteMenuItem], for note: PanelState.RecentNote) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.isSeparator { menu.addItem(.separator()); continue }
            let mi = NSMenuItem(title: item.label ?? "", action: #selector(noteItemChosen(_:)), keyEquivalent: "")
            mi.target = self
            mi.isEnabled = item.enabled
            mi.representedObject = NoteActionBox(action: item.id ?? "", note: note)
            menu.addItem(mi)
            // The Option-key variant inherits its parent's enabled state.
            if let alt = item.alt {
                let am = NSMenuItem(title: alt.label, action: #selector(noteItemChosen(_:)), keyEquivalent: "")
                am.target = self
                am.isEnabled = item.enabled
                am.isAlternate = true
                am.keyEquivalentModifierMask = .option
                am.representedObject = NoteActionBox(action: alt.id, note: note)
                menu.addItem(am)
            }
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func noteItemChosen(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? NoteActionBox, let c = coordinator else { return }
        Task { @MainActor in
            if let err = await c.performNoteAction(box.action, sessionDir: box.note.sessionDir, notePath: box.note.path) {
                c.showNotification("CXNotes", err, isError: true)
            }
        }
    }

    // MARK: Prompts

    private func floating<V: View>(_ size: NSSize, activating: Bool = false, @ViewBuilder _ view: () -> V) -> FloatingPanel {
        let p = FloatingPanel(size: size, activating: activating, content: view)
        p.level = .floating
        if let host = p.contentView?.subviews.first {
            host.layoutSubtreeIfNeeded()
            p.setContentSize(host.fittingSize)
        }
        p.setFrameOrigin(PanelPlacement.topCentre(panelSize: p.frame.size))
        p.orderFrontRegardless()
        return p
    }

    public func showMeetingBanner(_ ctx: MeetingBannerContext) {
        banner?.close()
        banner = floating(NSSize(width: 360, height: 84)) {
            MeetingBannerView(ctx: ctx, alphas: alphas,
                              primary: { [weak self] in
                                  guard let c = self?.coordinator else { return }
                                  if ctx.mode == "confirm" { Task { @MainActor in await c.meetingConfirmRecord() } }
                                  else { c.meetingTakeNotes() }
                              },
                              dismiss: { [weak self] in self?.coordinator?.meetingDismiss() })
        }
    }

    public func closeMeetingBanner() { banner?.close(); banner = nil }

    public var isPreRecordOpen: Bool { preRecord?.isVisible ?? false }

    public func showPreRecord(_ draft: MeetingContextDraft) {
        preRecord?.close()
        let p = floating(NSSize(width: 380, height: 300), activating: true) {
            PreRecordView(draft: draft, alphas: alphas,
                          start: { [weak self] d in
                              guard let c = self?.coordinator else { return }
                              Task { @MainActor in await c.preRecordStart(d) }
                          },
                          cancel: { [weak self] in self?.coordinator?.preRecordCancel() })
        }
        preRecord = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    public func closePreRecord() { preRecord?.close(); preRecord = nil }

    public var isSilencePromptOpen: Bool { silence?.isVisible ?? false }

    public func showSilencePrompt(_ reason: AutoStopReason, graceSeconds: Int) {
        silence?.close()
        let p = floating(NSSize(width: 480, height: 150)) {
            SilencePromptView(reason: reason, graceSeconds: graceSeconds, alphas: alphas,
                              keep: { [weak self] in self?.coordinator?.silenceKeepRecording() },
                              stopNow: { [weak self] in
                                  guard let c = self?.coordinator else { return }
                                  Task { @MainActor in await c.silenceStopNow() }
                              })
        }
        // The one prompt that acts on its own: the middle of the screen, not the
        // corner the notifications use, with a chime for someone looking away.
        if let work = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: work.midX - p.frame.width / 2, y: work.maxY - p.frame.height - 24))
        }
        silence = p
        NSSound(named: "Glass")?.play()
    }

    public func closeSilencePrompt() { silence?.close(); silence = nil }

    public func showFilingPrompt(noteTitle: String, candidates: [FilingCandidate]) {
        filing?.close()
        filing = floating(NSSize(width: 360, height: CGFloat(72 + (min(3, candidates.count) + 1) * 36 + 12))) {
            FilingPromptView(noteTitle: noteTitle, candidates: candidates, alphas: alphas,
                             choose: { [weak self] id in
                                 guard let c = self?.coordinator else { return false }
                                 let r = c.filingChoose(id)
                                 if !r.success, let e = r.error { c.showNotification("Could not move the note", e, isError: true) }
                                 return r.success
                             })
        }
    }

    public func closeFilingPrompt() { filing?.close(); filing = nil }

    // MARK: System

    public func openURL(_ url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        return NSWorkspace.shared.open(u)
    }

    public func openPath(_ path: String) -> String? {
        guard FS.exists(path) else { return "Not found: \(path)" }
        return NSWorkspace.shared.open(URL(fileURLWithPath: path)) ? nil : "Could not open \(path)"
    }

    public func openWithApplication(_ app: String, path: String) async -> Bool {
        guard let r = try? await ProcessRunner.run("/usr/bin/open", ["-a", app, path], timeout: 15) else { return false }
        return r.exitCode == 0
    }

    public func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    public func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public func moveToTrash(_ path: String) throws {
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    public func chooseDirectory(title: String, defaultPath: String?, button: String) async -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = button
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let d = defaultPath { panel.directoryURL = URL(fileURLWithPath: d) }
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    public func openSettingsWindow() {
        guard let backend else { return }
        NSApp.activate(ignoringOtherApps: true)
        SettingsWindowPresenter.present(backend: backend)
    }

    /// The live glass dial: every open surface re-tints. Prompts read the
    /// value when they are next built.
    public func applyGlass(_ transparency: Double) {
        alphas = .from(transparency: transparency)
        panelModel.state.alphas = alphas
    }

    public func registerMarkerHotKey(_ handler: @escaping () -> Void) -> Bool { hotKey.register(handler) }
    public func unregisterMarkerHotKey() { hotKey.unregister() }
}

final class TrayActionBox: NSObject {
    let action: TrayAction
    init(_ action: TrayAction) { self.action = action }
}

final class NoteActionBox: NSObject {
    let action: String
    let note: PanelState.RecentNote
    init(action: String, note: PanelState.RecentNote) { self.action = action; self.note = note }
}
