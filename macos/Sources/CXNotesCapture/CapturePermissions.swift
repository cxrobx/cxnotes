import Foundation
import AVFoundation
import CoreGraphics

/// The TCC grants the captures depend on, in one place.
///
/// Public surface:
///   `screenRecordingGranted()` / `requestScreenRecording()` — ScreenCaptureKit
///   `microphoneStatus()` / `requestMicrophone() async` — the sox mic track
///   `calendarStatus()` — EventKit, mapped as the calendar helper maps it
///   `callTapsSupported` — Core Audio process taps (macOS 14.2+, invariant #26)
///
/// Preflight calls never prompt; the `request…` calls may.
public enum CapturePermissions {
    /// Does this process already hold Screen Recording? Never prompts.
    public static func screenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Ask for Screen Recording (prompts once; later calls open nothing).
    /// Returns whether access is granted now — a fresh grant usually needs a
    /// relaunch before ScreenCaptureKit sees it.
    @discardableResult
    public static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public enum MicrophoneStatus: String, Sendable {
        case notDetermined = "not-determined"
        case restricted
        case denied
        case authorised
    }

    public static func microphoneStatus() -> MicrophoneStatus {
        microphoneStatus(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    static func microphoneStatus(_ status: AVAuthorizationStatus) -> MicrophoneStatus {
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorized: return .authorised
        @unknown default: return .denied
        }
    }

    /// Prompts if not yet determined; resolves with whether access is granted.
    public static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    public static func calendarStatus() -> CalendarAccessState {
        CalendarAccessState.current
    }

    /// Core Audio process taps arrived in macOS 14.2. Below that the call tap
    /// reports `unavailable` and exits 69.
    public static var callTapsSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }
}
