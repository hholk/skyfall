import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import SkyfallSession
import SkyfallVoice

// ---------------------------------------------------------------------------
// VoiceHealth — turns the two silent voice failures into a message on the
// bar, with the fix:
//
//   * the voice models are missing: the session reports a terse error and
//     stays muted. The bar says which part is missing and points to
//     Settings › Models.
//   * the microphone delivers digital silence (every level exactly 0.0):
//     the default input is off — typically the built-in microphone with the
//     MacBook lid closed. The bar names the device and points to Sound
//     settings. It clears as soon as real sound arrives.
//
// Runs on the app's event loop after each event is folded into the
// snapshot; it only edits the snapshot's status line.
// ---------------------------------------------------------------------------

@MainActor
final class VoiceHealth {
    /// Exact-zero input for this long counts as a dead microphone.
    let silenceWindow: TimeInterval
    private var silentSince: Date?
    private var shownWarning: String?

    init(silenceWindow: TimeInterval = 3) {
        self.silenceWindow = silenceWindow
    }

    /// Forget any silence tracking (new session).
    func reset() {
        silentSince = nil
        shownWarning = nil
    }

    // MARK: Missing assets

    /// The voice parts the engine needs that are not installed, by name;
    /// empty when the stack is complete. Same paths VoiceEngine loads.
    static func missingVoiceParts(modelsRoot: URL, engine: VoiceEngineKind = .parakeet) -> [String] {
        // Apple SpeechAnalyzer ships with the OS; nothing to download.
        switch engine {
        case .appleSpeechAnalyzer:
            return []
        case .fluidAudio:
            return FluidAudioASR().isAvailable ? [] : ["shared FluidAudio ASR service"]
        case .parakeet:
            break
        }
        var missing: [String] = []
        if sherpaLibraryPath(modelsRoot: modelsRoot) == nil { missing.append("speech runtime") }
        if parakeetDirectory(modelsRoot: modelsRoot) == nil { missing.append("Parakeet speech model") }
        let vad = modelsRoot.appendingPathComponent("voice/silero_vad_v5.onnx")
        if !FileManager.default.fileExists(atPath: vad.path) { missing.append("voice detector") }
        return missing
    }

    private static let missingPrefix = "Voice off: "

    /// The parts are installed now: take the message about them down.
    static func clearMissing(_ snapshot: inout SessionSnapshot) {
        guard snapshot.statusText?.hasPrefix(missingPrefix) == true else { return }
        snapshot.statusText = nil
        snapshot.statusIsError = false
    }

    static func missingMessage(_ parts: [String], engine: VoiceEngineKind = .parakeet) -> String {
        if engine == .fluidAudio {
            return "\(missingPrefix)shared FluidAudio ASR not running. Start com.hholk.shared-asr-fair-v1."
        }
        let list = ListFormatter.localizedString(byJoining: parts)
        return "\(missingPrefix)\(list) not installed. Download in Settings › Models"
    }

    // MARK: Event hook

    /// Adjust the status line after `event` was applied to `snapshot`.
    func process(
        _ event: SessionEvent, snapshot: inout SessionSnapshot, modelsRoot: URL,
        engine: VoiceEngineKind = .parakeet, now: Date = Date()
    ) {
        switch event {
        case .error:
            // The session's own error for a missing stack is terse; replace
            // it with what is missing and where to get it.
            let missing = Self.missingVoiceParts(modelsRoot: modelsRoot, engine: engine)
            if !missing.isEmpty {
                snapshot.statusText = Self.missingMessage(missing, engine: engine)
                snapshot.statusIsError = true
            }
        case let .inputLevel(level):
            trackSilence(level: level, snapshot: &snapshot, now: now)
        case let .state(state):
            if state == .micMuted {
                clearWarning(&snapshot)
                silentSince = nil
            }
        default:
            break
        }
    }

    private func trackSilence(level: Double, snapshot: inout SessionSnapshot, now: Date) {
        let live = snapshot.state == .listening || snapshot.state == .speaking
        guard live, snapshot.micEnabled || snapshot.state == .listening else {
            silentSince = nil
            return
        }
        if level > 0 {
            silentSince = nil
            clearWarning(&snapshot)
            return
        }
        let since = silentSince ?? now
        silentSince = since
        guard shownWarning == nil, now.timeIntervalSince(since) >= silenceWindow else { return }
        // Never cover another error (a missing model, a failed request).
        if snapshot.statusIsError { return }
        let warning = Self.silenceMessage()
        snapshot.statusText = warning
        snapshot.statusIsError = true
        shownWarning = warning
    }

    private func clearWarning(_ snapshot: inout SessionSnapshot) {
        guard let shownWarning else { return }
        if snapshot.statusText == shownWarning {
            snapshot.statusText = nil
            snapshot.statusIsError = false
        }
        self.shownWarning = nil
    }

    /// "No sound from <device>": with the lid closed (no built-in display
    /// active) and a built-in default input, say so — that microphone is off.
    static func silenceMessage() -> String {
        let device = AVCaptureDevice.default(for: .audio)
        let name = device?.localizedName ?? "the microphone"
        let builtInInput = device?.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn)
        if builtInInput && !builtInDisplayActive() {
            return "No sound: \(name) is off with the lid closed. Choose another input in Sound settings."
        }
        return "No sound from \(name). Check the input in Sound settings."
    }

    private static func builtInDisplayActive() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return true }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return true }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) != 0 }
    }
}
