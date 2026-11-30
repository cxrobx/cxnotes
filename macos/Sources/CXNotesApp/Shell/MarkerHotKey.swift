import Carbon.HIToolbox
import Foundation

/// The global ⌘⇧M "drop a marker" shortcut (Electron's
/// `globalShortcut.register('CommandOrControl+Shift+M')`).
///
/// Carbon `RegisterEventHotKey`, not an `NSEvent` global monitor: a hot key
/// needs NO Accessibility / Input Monitoring grant (a global key monitor
/// does, and silently receives nothing without it), it consumes the
/// keystroke instead of letting it fall through to the meeting app, and
/// registration fails loudly when another app already owns the combination —
/// which is the case the JS warned about. Registered only while recording, so
/// the combination is free for other apps the rest of the time.
@MainActor
final class MarkerHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var handler: (() -> Void)?

    static let signature: OSType = 0x4358_4e54 // 'CXNT'

    /// Returns false when the combination is taken.
    func register(_ action: @escaping () -> Void) -> Bool {
        unregister()
        handler = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<MarkerHotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { hotKey.handler?() } }
            return noErr
        }, 1, &spec, me, &handlerRef)
        guard installed == noErr else { return false }

        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(cmdKey | shiftKey), id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            unregister()
            return false
        }
        return true
    }

    func unregister() {
        if let ref = hotKeyRef { UnregisterEventHotKey(ref) }
        if let h = handlerRef { RemoveEventHandler(h) }
        hotKeyRef = nil
        handlerRef = nil
        handler = nil
    }
}
