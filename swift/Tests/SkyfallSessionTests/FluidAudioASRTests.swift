import CryptoKit
import Darwin
import Foundation
import SkyfallVoice
import Testing
@testable import SkyfallSession

// ---------------------------------------------------------------------------
// FluidAudioASR — speaks ASR protocol v1 on the shared fair socket.
// A one-shot Unix-socket server stands in for `com.hholk.shared-asr-fair-v1`.
// ---------------------------------------------------------------------------

private final class FakeASRServer: @unchecked Sendable {
    let path: String
    private let fd: Int32
    private let response: [String: Any]
    private let lock = NSLock()
    private var _request: [String: Any]?
    private var _audio: Data?

    init(response: [String: Any]) throws {
        self.response = response
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("skyfall-asr-\(UUID().uuidString.prefix(8)).sock")
        self.path = url.path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FluidAudioASRError.unavailable("socket failed") }
        self.fd = fd
        guard AgentSocket.with(url, { bind(fd, $0, $1) }), listen(fd, 1) == 0 else {
            close(fd)
            throw FluidAudioASRError.unavailable("bind/listen failed")
        }
        Thread.detachNewThread { [self] in self.serve() }
    }

    private func serve() {
        let peer = accept(fd, nil, nil)
        guard peer >= 0 else { return }
        defer { close(peer) }
        if let line = AgentSocket.readLine(from: peer),
           let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            lock.lock()
            _request = object
            if let items = object["items"] as? [[String: Any]],
               let audio = items.first?["audio"] as? String {
                _audio = try? Data(contentsOf: URL(fileURLWithPath: audio))
            }
            lock.unlock()
        }
        let data = try? JSONSerialization.data(withJSONObject: response)
        if var data {
            data.append(0x0A)
            _ = AgentSocket.write(data, to: peer)
        }
    }

    var request: [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return _request
    }

    var audio: Data? {
        lock.lock()
        defer { lock.unlock() }
        return _audio
    }

    func stop() {
        shutdown(fd, SHUT_RDWR)
        close(fd)
        unlink(path)
    }
}

private func makeSamples() -> [Float] {
    (0..<1600).map { Float(sin(Double($0) * 0.1)) * 0.5 }
}

@Suite struct FluidAudioASRTests {
    @Test("The default socket is the shared fair v1 socket")
    func defaultSocket() {
        #expect(FluidAudioASR.defaultSocketPath == "~/.local/state/shared-asr-isolated/asr-fair-v1.sock")
        #expect(FluidAudioASR().socketPath.hasSuffix("/.local/state/shared-asr-isolated/asr-fair-v1.sock"))
    }

    @Test("The request is protocol v1 with a sha256 id, and items[0].text is returned")
    func transcribeSuccess() async throws {
        let server = try FakeASRServer(response: [
            "version": 1,
            "items": [["id": "ignored", "text": "  hello skyfall  \n"]],
        ])
        defer { server.stop() }
        let text = try await FluidAudioASR(socketPath: server.path).transcribe(makeSamples())
        #expect(text == "hello skyfall")
        let request = try #require(server.request)
        #expect(request["version"] as? Int == 1)
        #expect(request["operation"] as? String == "transcribe")
        #expect(request["app"] as? String == "skyfall")
        let items = try #require(request["items"] as? [[String: Any]])
        #expect(items.count == 1)
        let item = try #require(items.first)
        let audioPath = try #require(item["audio"] as? String)
        #expect(audioPath.hasPrefix("/"))
        let audio = try #require(server.audio)
        let expected = SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        #expect(item["id"] as? String == expected)
    }

    @Test("A top-level error is surfaced")
    func topLevelError() async throws {
        let server = try FakeASRServer(response: ["error": "Expected app folio or youtube"])
        defer { server.stop() }
        await #expect {
            _ = try await FluidAudioASR(socketPath: server.path).transcribe(makeSamples())
        } throws: { error in
            "\(error)".contains("Expected app folio or youtube")
        }
    }

    @Test("An item-level error is surfaced")
    func itemError() async throws {
        let server = try FakeASRServer(response: [
            "version": 1,
            "items": [["id": "x", "error": "ASR worker exited"]],
        ])
        defer { server.stop() }
        await #expect {
            _ = try await FluidAudioASR(socketPath: server.path).transcribe(makeSamples())
        } throws: { error in
            "\(error)".contains("ASR worker exited")
        }
    }

    @Test("A response without items is an error")
    func missingItems() async throws {
        let server = try FakeASRServer(response: ["version": 1])
        defer { server.stop() }
        await #expect {
            _ = try await FluidAudioASR(socketPath: server.path).transcribe(makeSamples())
        } throws: { error in
            "\(error)".contains("no items")
        }
    }

    @Test("An empty utterance returns without touching the socket")
    func emptyUtterance() async throws {
        let asr = FluidAudioASR(socketPath: "/tmp/does-not-exist-\(UUID().uuidString).sock")
        #expect(try await asr.transcribe([]) == "")
    }
}
