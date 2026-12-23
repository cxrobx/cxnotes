import Foundation
import CXNotesKit

// Port of `utils/audioDevices.js`.
//
// Public surface:
//   AudioDevices.listInputDevices(retryDelayMs:exec:sleep:) -> [AudioInputDevice]
//   AudioDevices.findDefaultMicrophone(exec:) -> AudioInputDevice?
//   AudioDevices.findDefaultOutputDevice(exec:) -> String?
//   AudioDevices.verifyInputDevice(_:exec:) -> Bool
//   AudioDevices.checkSckAvailable(helpers:) async -> SckAvailability
//
// `findBlackHoleDevice()` used to live here, backing a sox+BlackHole fallback
// for system audio. Both are gone (gotcha #2): BlackHole is a virtual cable, so
// unless the user routed system output through a Multi-Output Device it carried
// nothing, and the fallback wrote a correctly-sized silent WAV instead of
// failing. ScreenCaptureKit is now the only system-audio path, and its absence
// is an error, not a detour. Do not re-add a BlackHole detector.

public struct AudioInputDevice: Equatable, Sendable {
    public var name: String
    public var channels: Int
    public var sampleRate: String
    public var transport: String
    public var isDefault: Bool

    public init(name: String, channels: Int, sampleRate: String, transport: String, isDefault: Bool) {
        self.name = name; self.channels = channels; self.sampleRate = sampleRate
        self.transport = transport; self.isDefault = isDefault
    }
}

public struct SckAvailability: Equatable, Sendable {
    public var available: Bool
    public var permitted: Bool?
    public var reason: String?
}

public enum AudioDevices {
    /// Delay before the second enumeration attempt when the first finds nothing.
    public static let enumerationRetryDelayMs = 750

    /// Runs `system_profiler SPAudioDataType 2>&1` and returns its text, or
    /// throws. Injectable for tests (the JS `_exec`).
    public typealias Exec = () throws -> String

    public static let systemProfilerExec: Exec = {
        guard let r = ProcessRunner.runSync("/usr/sbin/system_profiler", ["SPAudioDataType"], timeout: 20) else {
            throw CXNotesError("system_profiler could not be started")
        }
        // `2>&1`: the JS merged stderr into the parsed text.
        return r.stdout + r.stderr
    }

    // Device name line: indented by EXACTLY 8 spaces, followed by a colon
    // (gotcha #1 — the parsing is indent-based; do not change it).
    private static let deviceLine = try! NSRegularExpression(pattern: #"^        (\S.+?):\s*$"#)
    // Properties are indented 10+ spaces.
    private static let propLine = try! NSRegularExpression(pattern: #"^\s{10,}(.+?):\s+(.+)$"#)

    static func match(_ re: NSRegularExpression, _ line: String) -> [String]? {
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
    }

    /// List every audio input device, parsed from system_profiler.
    ///
    /// A transient audio-graph state (wake from sleep, a coreaudiod restart,
    /// Continuity device churn) can make system_profiler momentarily report no
    /// devices at all. A Mac always has at least its built-in microphone, so an
    /// empty list is treated as a blip: retry once after a short pause rather
    /// than letting a single bad read report the microphone as missing.
    public static func listInputDevices(retryDelayMs: Int = enumerationRetryDelayMs,
                                        exec: Exec = systemProfilerExec,
                                        sleep: (Int) -> Void = { usleep(UInt32($0) * 1000) }) -> [AudioInputDevice] {
        let first = listInputDevicesOnce(exec)
        if !first.isEmpty { return first }
        cxlog.warn("No audio input devices found — retrying once in \(retryDelayMs)ms (transient enumeration blip?)")
        sleep(retryDelayMs)
        return listInputDevicesOnce(exec)
    }

    /// Single enumeration attempt: run system_profiler and parse its output.
    static func listInputDevicesOnce(_ exec: Exec) -> [AudioInputDevice] {
        let output: String
        do { output = try exec() } catch {
            cxlog.error("Failed to list input devices: \(error)")
            return []
        }
        return parseInputDevices(output)
    }

    public static func parseInputDevices(_ output: String) -> [AudioInputDevice] {
        var devices: [AudioInputDevice] = []
        var currentDevice: String?
        var hasInputChannels = false
        var inputChannels = 0
        var sampleRate = ""
        var transport = ""
        var isDefault = false

        func flush() {
            if let currentDevice, hasInputChannels, inputChannels > 0 {
                devices.append(AudioInputDevice(name: currentDevice, channels: inputChannels, sampleRate: sampleRate,
                                                transport: transport, isDefault: isDefault))
            }
        }

        for line in output.components(separatedBy: "\n") {
            if let m = match(deviceLine, line) {
                flush()
                currentDevice = m[0]
                hasInputChannels = false
                inputChannels = 0
                sampleRate = ""
                transport = ""
                isDefault = false
                continue
            }
            if currentDevice == nil { continue }
            if let m = match(propLine, line) {
                let key = m[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = m[1].trimmingCharacters(in: .whitespaces)
                switch key {
                case "input channels":
                    hasInputChannels = true
                    inputChannels = parseLeadingInt(value) ?? 0
                case "current samplerate": sampleRate = value
                case "transport": transport = value
                case "default input device": isDefault = value.lowercased() == "yes"
                default: break
                }
            }
        }
        flush()
        return devices
    }

    /// `parseInt(value, 10)`: the leading integer, if any.
    static func parseLeadingInt(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        var digits = ""
        for (i, c) in t.enumerated() {
            if c.isASCII, c.isNumber { digits.append(c) } else if i == 0, c == "-" || c == "+" { digits.append(c) } else { break }
        }
        return Int(digits)
    }

    /// Find the default microphone device.
    public static func findDefaultMicrophone(exec: Exec = systemProfilerExec) -> AudioInputDevice? {
        let devices = listInputDevices(exec: exec)
        if devices.isEmpty { return nil }
        // First try: device marked as default.
        if let d = devices.first(where: { $0.isDefault }) { return d }
        // Fallback: first non-BlackHole, non-virtual input device.
        if let d = devices.first(where: {
            let n = $0.name.lowercased()
            return !n.contains("blackhole") && !n.contains("virtual") && !n.contains("aggregate")
        }) { return d }
        // Last resort: first device that isn't BlackHole.
        return devices.first(where: { !$0.name.lowercased().contains("blackhole") }) ?? devices[0]
    }

    /// The name of the current default OUTPUT device.
    ///
    /// Used to make `sckSilentWarning()` diagnosable. A silent system track means
    /// something different depending on where audio was going: a physical output
    /// points at SCK itself being starved or wedged (gotcha #5), while a virtual
    /// or aggregate output suggests there was no real signal on the bus.
    /// system_profiler does not list an aggregate device's sub-devices, so this
    /// reports the name only.
    public static func findDefaultOutputDevice(exec: Exec = systemProfilerExec) -> String? {
        guard let output = try? exec() else { return nil }
        var currentDevice: String?
        for line in output.components(separatedBy: "\n") {
            if let m = match(deviceLine, line) { currentDevice = m[0]; continue }
            guard let currentDevice else { continue }
            if let m = match(propLine, line) {
                let key = m[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = m[1].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "default output device" && value == "yes" { return currentDevice }
            }
        }
        return nil
    }

    /// Is a named input device available?
    public static func verifyInputDevice(_ deviceName: String, exec: Exec = systemProfilerExec) -> Bool {
        listInputDevices(exec: exec).contains { $0.name == deviceName }
    }

    /// Is ScreenCaptureKit usable here? macOS 13+, the capture available, and
    /// the Screen Recording grant (the `--check` probe: exit 0 permitted, 2 denied).
    public static func checkSckAvailable(helpers: CaptureHelpers,
                                         osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) async -> SckAvailability {
        if osMajorVersion < 13 {
            return SckAvailability(available: false, permitted: nil, reason: "macOS 13.0+ required for ScreenCaptureKit")
        }
        if !helpers.isAvailable(.sckAudio) {
            return SckAvailability(available: false, permitted: nil, reason: "SCK binary not found")
        }
        let result = await helpers.run(.sckAudio, arguments: ["--check"], timeout: 10)
        if result.exitCode == 0 { return SckAvailability(available: true, permitted: true, reason: nil) }
        if result.exitCode == CaptureHelperKind.exitPermissionDenied {
            return SckAvailability(available: true, permitted: false, reason: "Screen Recording permission not granted")
        }
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return SckAvailability(available: false, permitted: nil, reason: stderr.isEmpty ? "SCK check failed" : stderr)
    }
}
