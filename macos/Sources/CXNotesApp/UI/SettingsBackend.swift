import Foundation
import CXNotesKit

/// The contract between the settings window and the coordinator — the native
/// twin of `preload.js`'s `REQUEST_CHANNELS` / `EVENT_CHANNELS`. One method per
/// former IPC channel, with the SAME payload and result JSON shapes the
/// Electron renderer (`renderer/app.js`) consumed, so the settings window ports
/// from `app.js` one-to-one and the coordinator ports each `ipcMain.handle`
/// one-to-one. Results that were `{success, error?}` stay that shape.
///
/// The window is a VIEW (invariant #15 applies to it as to the panel): every
/// effect goes through the coordinator's guarded paths (`stopRecording()` is
/// still the one stop path, invariant #9; `settings:update` still skips
/// recorder re-initialisation mid-recording, invariant #11).
public protocol SettingsBackend: AnyObject {
    // Recording controls
    func startRecording() async -> JSONValue                 // recording:start
    func stopRecording() async -> JSONValue                  // recording:stop
    func getRecordingStatus() async -> JSONValue             // recording:status

    // Stored recordings
    func listRecordings() async -> JSONValue                 // files:list
    func getStorageStats() async -> JSONValue                // files:stats
    func deleteRecording(_ filename: String) async -> JSONValue   // files:delete
    func cleanupOldRecordings() async -> JSONValue           // files:cleanup
    func openFile(_ path: String) async -> JSONValue         // files:open

    // Processing
    func transcribeRecording(_ wavPath: String) async -> JSONValue      // process:transcribe
    func generateNotes(_ transcriptPath: String) async -> JSONValue     // process:summarise
    func processRecording(_ wavPathOrSessionDir: String) async -> JSONValue // process:full
    func reprocessSession(_ sessionDir: String) async -> JSONValue      // session:reprocess
    func resummariseSession(_ sessionDir: String) async -> JSONValue    // session:resummarise
    func getProcessingStatus() async -> JSONValue            // processing:status

    // Audio
    func listInputDevices() async -> JSONValue               // audio:listInputDevices
    func runPreflight() async -> JSONValue                   // audio:preflight

    // Settings
    func getSettings() async -> JSONValue                    // settings:get
    func updateSettings(_ patch: JSONValue) async -> JSONValue   // settings:update
    func previewGlass(_ transparency: Double)                // glass:preview (persists nothing)
    func resetSettings() async -> JSONValue                  // settings:reset

    // Calendar
    func getCalendarPermissionState() async -> JSONValue     // calendar:getPermissionState
    func requestCalendarPermission() async -> JSONValue      // calendar:requestPermission
    func openCalendarPrivacySettings()                       // calendar:openPrivacySettings

    // Host system
    func checkDependencies() async -> JSONValue              // system:dependencies
    func getVersion() -> String                              // system:version
    func openOutputDirectory()                               // system:openOutputDir
    func chooseOutputDirectory() async -> JSONValue          // system:chooseOutputDir
    func chooseVaultDirectory() async -> JSONValue           // system:chooseVaultDir
    func detectVaultDirectory() async -> JSONValue           // system:detectVaultDir
    func requestScreenCapturePermission() async -> JSONValue // system:requestScreenCapturePermission
    func confirmAction(_ options: JSONValue) async -> Bool   // dialog:confirm

    /// Push channels: `recording:update`, `recording:levels`,
    /// `processing:progress`, `processing:complete`, `recordings:changed`,
    /// `companion-mode-status`. The handler receives (channel, payload) on the
    /// main thread. Returns a token for `unsubscribe`.
    func subscribe(_ handler: @escaping (String, JSONValue) -> Void) -> UUID
    func unsubscribe(_ token: UUID)
}
