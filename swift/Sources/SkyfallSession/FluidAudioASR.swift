import Darwin
import CryptoKit
import Foundation
import SkyfallVoice

// ---------------------------------------------------------------------------
// FluidAudioASR — the shared local ASR service every project on this Mac uses
// (`~/Library/LaunchAgents/com.hholk.shared-asr-fair-v1.plist`, model `ultra`).
//
// Protocol v1: one JSON line
// `{"version":1,"operation":"transcribe","app":"skyfall",
//   "items":[{"id":"<sha256 of WAV>","audio":"<abs path>"}]}` goes over the
// service's Unix socket; one JSON line
// `{"version":1,"items":[{"id":"...","text":"..."}]}` (or a top-level
// `error`) comes back. Audio never leaves the machine.
// ---------------------------------------------------------------------------

public enum FluidAudioASRError: Error, LocalizedError {
    case unavailable(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        case .failed(let message): return message
        }
    }
}

public struct FluidAudioASR: Sendable {
    public static let defaultSocketPath = "~/.local/state/shared-asr-isolated/asr-fair-v1.sock"
    public static let app = "skyfall"
    public let socketPath: String

    public init(socketPath: String? = nil) {
        let raw = socketPath
            ?? ProcessInfo.processInfo.environment["SKYFALL_FLUIDAUDIO_SOCKET"]
            ?? ProcessInfo.processInfo.environment["FLUIDAUDIO_ASR_SOCKET"]
            ?? Self.defaultSocketPath
        self.socketPath = NSString(string: raw).expandingTildeInPath
    }

    public var isAvailable: Bool {
        FileManager.default.fileExists(atPath: socketPath)
    }

    /// Transcribe 16 kHz mono float samples through the shared service.
    public func transcribe(_ samples: [Float], sampleRate: Double = 16000) async throws -> String {
        let path = socketPath
        return try await Task.detached(priority: .userInitiated) {
            try Self.transcribeSync(samples: samples, sampleRate: sampleRate, socketPath: path)
        }.value
    }

    private static func transcribeSync(samples: [Float], sampleRate: Double, socketPath: String) throws -> String {
        guard !samples.isEmpty else { return "" }
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skyfall-asr-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        do {
            try WavFile(sampleRate: sampleRate, samples: samples).write(to: wavURL)
        } catch {
            throw FluidAudioASRError.failed("Could not write audio for the shared ASR: \(error)")
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw FluidAudioASRError.unavailable("Could not open a socket for the shared ASR")
        }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxPath = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count <= maxPath else {
            throw FluidAudioASRError.unavailable("Shared ASR socket path is too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            pathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            throw FluidAudioASRError.unavailable(
                "Shared ASR is not running at \(socketPath): \(String(cString: strerror(errno)))"
            )
        }

        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let wavData = try Data(contentsOf: wavURL)
        let digest = SHA256.hash(data: wavData).map { String(format: "%02x", $0) }.joined()
        let requestObject: [String: Any] = [
            "version": 1,
            "operation": "transcribe",
            "app": Self.app,
            "items": [["id": digest, "audio": wavURL.path]],
        ]
        let payload = try JSONSerialization.data(withJSONObject: requestObject)
        var request = payload
        request.append(0x0A)
        try request.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let written = send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                if written <= 0 {
                    if errno == EINTR { continue }
                    throw FluidAudioASRError.failed(
                        "Shared ASR send failed: \(String(cString: strerror(errno)))"
                    )
                }
                sent += written
            }
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 2_000_000 {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count <= 0 {
                if count < 0 && errno == EINTR { continue }
                break
            }
            data.append(contentsOf: buffer[0..<count])
            if buffer[0..<count].contains(0x0A) { break }
        }
        guard !data.isEmpty else {
            throw FluidAudioASRError.failed("Shared ASR closed the connection")
        }
        let line = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first ?? data
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
            throw FluidAudioASRError.failed("Shared ASR answered unreadable JSON")
        }
        if let error = object["error"] {
            throw FluidAudioASRError.failed((error as? String) ?? "Shared ASR error: \(error)")
        }
        guard let items = object["items"] as? [[String: Any]], let item = items.first else {
            throw FluidAudioASRError.failed("Shared ASR answered no items")
        }
        if let error = item["error"] {
            throw FluidAudioASRError.failed((error as? String) ?? "Shared ASR item error: \(error)")
        }
        return ((item["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
