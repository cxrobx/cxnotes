// TEMPORARY — delete this file when agent F's `Settings/` lands.
//
// F provides `public enum SettingsWindowPresenter { @MainActor public static
// func present(backend: SettingsBackend) }` in `Settings/`. This stub exists
// only so this worktree compiles before that merge; the two declarations
// collide by design, so the merge cannot silently keep both.
import AppKit

public enum SettingsWindowPresenter {
    @MainActor
    public static func present(backend: SettingsBackend) {
        let alert = NSAlert()
        alert.messageText = "Settings"
        alert.informativeText = "The native settings window is not built into this copy yet."
        alert.runModal()
    }
}
