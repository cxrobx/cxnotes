import Foundation
import ServiceManagement
import CXNotesKit

/// Native login-item registration — port of `services/startupLaunch.js`,
/// re-implemented on `SMAppService.mainApp` (macOS 13+).
///
/// Same semantics as the Electron version:
/// - The default (`launchAtStartup`, true) is applied ONCE, recorded by
///   `launchAtStartupInitialised`; later launches only READ the OS state, so an
///   item the user disabled in System Settings is never re-registered.
/// - A preference is persisted only after the native registration verifies.
/// - A development build is never registered (it would register the wrong
///   binary) — `isPackagedApp` is an input.
/// - `requires-approval` reads as on-but-pending, and is not retried.
public protocol LoginItemService: AnyObject {
    /// `openAtLogin` + a status string (`enabled` / `requires-approval` /
    /// `not-registered` / `not-found`). Throws if the OS state is unreadable.
    func read() throws -> (openAtLogin: Bool, status: String)
    /// Register / unregister. Errors are swallowed by the caller, which
    /// verifies by re-reading (as Electron's `setLoginItemSettings` did).
    func setOpenAtLogin(_ enabled: Bool) throws
}

/// The production service: the running app itself as a login item.
@available(macOS 13.0, *)
public final class MainAppLoginItemService: LoginItemService {
    public init() {}
    public func read() throws -> (openAtLogin: Bool, status: String) {
        switch SMAppService.mainApp.status {
        case .enabled: return (true, "enabled")
        case .requiresApproval: return (false, "requires-approval")
        case .notRegistered: return (false, "not-registered")
        case .notFound: return (false, "not-found")
        @unknown default: return (false, "not-registered")
        }
    }
    public func setOpenAtLogin(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

public struct StartupLaunchState: Equatable, Sendable {
    public var launchAtStartup: Bool
    public var launchAtStartupAvailable: Bool
    public var launchAtStartupStatus: String
    public var launchAtStartupError: String

    public var json: JSONValue {
        ["launchAtStartup": .bool(launchAtStartup), "launchAtStartupAvailable": .bool(launchAtStartupAvailable),
         "launchAtStartupStatus": .string(launchAtStartupStatus), "launchAtStartupError": .string(launchAtStartupError)]
    }
}

public struct StartupLaunchError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

public final class StartupLaunch {
    let service: LoginItemService?
    let store: SettingsAccess
    public let available: Bool

    /// - Parameter isPackagedApp: false for a dev / `swift run` build, which must
    ///   never register itself.
    public init(service: LoginItemService?, store: SettingsAccess, isPackagedApp: Bool) {
        self.service = service
        self.store = store
        self.available = isPackagedApp && service != nil
    }

    public func getSettings() -> StartupLaunchState {
        guard available, let service else {
            return StartupLaunchState(launchAtStartup: false, launchAtStartupAvailable: false,
                                      launchAtStartupStatus: "unavailable",
                                      launchAtStartupError: "Launch on startup is available in the installed macOS app.")
        }
        do {
            let item = try service.read()
            // A checked switch with a pending message: registered, awaiting approval.
            return StartupLaunchState(
                launchAtStartup: item.openAtLogin || item.status == "requires-approval",
                launchAtStartupAvailable: true,
                launchAtStartupStatus: item.status.isEmpty ? (item.openAtLogin ? "enabled" : "not-registered") : item.status,
                launchAtStartupError: "")
        } catch {
            return StartupLaunchState(launchAtStartup: false, launchAtStartupAvailable: false,
                                      launchAtStartupStatus: "error",
                                      launchAtStartupError: "Could not read startup settings: \(error.localizedDescription)")
        }
    }

    @discardableResult
    public func initialise() throws -> StartupLaunchState {
        let state = getSettings()
        if state.launchAtStartupStatus == "error" { throw StartupLaunchError(message: state.launchAtStartupError) }
        if !available || store.get("launchAtStartupInitialised").boolValue == true { return state }
        // Apply the default once; afterwards only read the OS state.
        if state.launchAtStartup {
            remember(true)
            return state
        }
        return try setEnabled(store.get("launchAtStartup").boolValue == true)
    }

    /// A non-boolean toggle can't reach here (Swift types it); the JSON entry
    /// point `setEnabled(json:)` keeps the JS check.
    @discardableResult
    public func setEnabled(_ enabled: Bool) throws -> StartupLaunchState {
        let current = getSettings()
        if !current.launchAtStartupAvailable { throw StartupLaunchError(message: current.launchAtStartupError) }
        var underlying = ""
        if current.launchAtStartup != enabled {
            do { try service?.setOpenAtLogin(enabled) } catch { underlying = " (\(error.localizedDescription))" }
        }
        let state = getSettings()
        if !state.launchAtStartupAvailable { throw StartupLaunchError(message: state.launchAtStartupError) }
        if state.launchAtStartup != enabled {
            throw StartupLaunchError(message:
                "macOS did not update launch on startup. Check System Settings > General > Login Items.\(underlying)")
        }
        // Only persist a preference after verifying the native registration.
        remember(enabled)
        return state
    }

    @discardableResult
    public func setEnabled(json value: JSONValue) throws -> StartupLaunchState {
        guard case .bool(let b) = value else { throw StartupLaunchError(message: "Launch on startup must be a boolean.") }
        return try setEnabled(b)
    }

    func remember(_ enabled: Bool) {
        store.set("launchAtStartup", .bool(enabled))
        store.set("launchAtStartupInitialised", true)
    }
}
