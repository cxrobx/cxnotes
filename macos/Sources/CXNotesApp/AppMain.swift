import AppKit
import CXNotesKit
import CXNotesFiling

/// The executable's entry points, called from `main.swift` AFTER
/// `CaptureCLI.dispatch` has had its turn at the helper flags.
///
/// Public surface:
///   CXNotesMain.checkDependenciesCLI() -> Int32   `--check-dependencies`
///   CXNotesMain.run()                              the menu-bar app
public enum CXNotesMain {
    /// `--check-dependencies`: print the same block the app logs at launch and
    /// exit 0 when the hard requirements are met (sox + a transcriber — the
    /// gate the "Setup Required" welcome uses), else 1. Run by
    /// `scripts/build-and-install.sh` under launchd's bare PATH, which is how a
    /// Dock launch sees the world (gotcha #14). A missing microphone, AI CLI or
    /// Screen Recording grant is printed but does not fail it: those are
    /// per-machine and per-user, not a broken build.
    @MainActor
    public static func checkDependenciesCLI() -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        FileLog.shared.echoToStderr = false
        let env = AppEnvironment.live(ui: HeadlessUI())
        let coordinator = Coordinator(environment: env)
        var report: DependencyReport?
        Task { @MainActor in
            report = await coordinator.checkDependencies(print: { Swift.print($0) })
        }
        // ScreenCaptureKit's check wants a live run loop on the main thread.
        while report == nil {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        }
        let r = report!
        print("PATH: \(ProcessInfo.processInfo.environment["PATH"] ?? "")")
        print("child PATH: \(BinaryResolver.childPATH())")
        return (r.sox && r.transcription) ? 0 : 1
    }

    @MainActor
    public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // Menu bar only (LSUIElement is in Info.plist; this covers `swift run`).
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: Coordinator?
    private var ui: AppKitUI?
    private var backend: AppBackend?
    private var shutdownStarted = false
    private var shutdownFinished = false
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        cxlog.info("PATH: \(ProcessInfo.processInfo.environment["PATH"] ?? "")")

        // Refuse to run twice — two recorders would fight over the microphone.
        if let id = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                cxlog.info("CXNotes is already running — leaving the first instance alone.")
                shutdownFinished = true
                NSApp.terminate(nil)
                return
            }
        }

        let ui = AppKitUI()
        let coordinator = Coordinator(environment: .live(ui: ui))
        let backend = AppBackend(coordinator: coordinator)
        ui.coordinator = coordinator
        ui.backend = backend
        ui.applyGlass(coordinator.store.double("windowTransparency") ?? SettingsStore.transparencyDefault)
        self.ui = ui
        self.coordinator = coordinator
        self.backend = backend
        AppTerminator.requestQuit = { NSApp.terminate(nil) }

        // SIGTERM (e.g. `kill`, launchd) takes the same drain as Quit.
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { cxlog.info("Signal \(sig) received — quitting"); NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }

        ui.installStatusItem()
        ui.requestNotificationAuthorisation()
        Task { @MainActor in await coordinator.launch() }
    }

    /// `before-quit`, deferred: stop and drain every child before the process
    /// goes (invariant #21). Without the deferral the app exits the instant
    /// after signalling its children and anything slow to die is orphaned.
    ///
    /// Deferred by CANCELLING and re-issuing, not `.terminateLater`: the
    /// latter spins a nested run loop inside whatever called `terminate`, and
    /// when that is a main-queue item (the SIGTERM source, a main-actor Task
    /// from the menu) the main queue is blocked for the duration — the
    /// main-actor drain could never run and the app hung (found by the smoke
    /// test's `kill -TERM`). So: first call starts the drain and cancels; the
    /// drain calls `terminate` again when done, which then proceeds.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Log writes are queued off the main thread; flush them before the
        // process goes, so the shutdown's own lines reach the file.
        if shutdownFinished { cxlog.flush(); return .terminateNow }
        guard let coordinator else { cxlog.flush(); return .terminateNow }
        if !shutdownStarted {
            shutdownStarted = true
            Task { @MainActor in
                await coordinator.shutdown()
                self.shutdownFinished = true
                NSApp.terminate(nil)
            }
        }
        return .terminateCancel
    }

    /// A menu-bar app outlives its windows.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// A UI that shows nothing, for the CLI modes.
@MainActor
final class HeadlessUI: AppUI {
    func notify(title: String, body: String, isError: Bool) {}
    func alert(_ spec: AlertSpec) async -> Int { spec.buttons.count - 1 }
    func setTrayTitle(_ title: String) {}
    func setTrayToolTip(_ tip: String) {}
    func setTrayMenu(_ entries: [TrayMenuEntry]) {}
    var isPanelOpen: Bool { false }
    func showPanel(_ state: PanelState) {}
    func closePanel() {}
    func pushPanel(_ state: PanelState) {}
    func showNoteMenu(_ items: [NoteMenuItem], for note: PanelState.RecentNote) {}
    func showMeetingBanner(_ ctx: MeetingBannerContext) {}
    func closeMeetingBanner() {}
    func showPreRecord(_ draft: MeetingContextDraft) {}
    func closePreRecord() {}
    var isPreRecordOpen: Bool { false }
    func showSilencePrompt(_ reason: AutoStopReason, graceSeconds: Int) {}
    func closeSilencePrompt() {}
    var isSilencePromptOpen: Bool { false }
    func showFilingPrompt(noteTitle: String, candidates: [FilingCandidate]) {}
    func closeFilingPrompt() {}
    func openURL(_ url: String) -> Bool { false }
    func openPath(_ path: String) -> String? { "headless" }
    func openWithApplication(_ app: String, path: String) async -> Bool { false }
    func revealInFinder(_ path: String) {}
    func copyToClipboard(_ text: String) {}
    func moveToTrash(_ path: String) throws {}
    func chooseDirectory(title: String, defaultPath: String?, button: String) async -> String? { nil }
    func openSettingsWindow() {}
    func applyGlass(_ transparency: Double) {}
    func registerMarkerHotKey(_ handler: @escaping () -> Void) -> Bool { false }
    func unregisterMarkerHotKey() {}
}
