import Foundation
import KumandaCore
import Testing
@testable import Kumanda

private func exchange(_ data: Data, path: String, verifyPeer: @escaping CLIPeerVerifier = CLIPeerVerification.verify, responseTimeout: TimeInterval = 30) async throws -> Data {
    try await blocking { try CLISocket.exchange(data, path: path, verifyPeer: verifyPeer, responseTimeout: responseTimeout) }
}

/// Writes raw bytes (no client-side framing checks) and reads one response frame.
private func sendRaw(_ bytes: Data, path: String) async throws -> Data {
    try await blocking { () throws -> Data in
        let fd = try CLISocket.connect(to: path)
        defer { close(fd) }
        _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress!, $0.count, 0) }
        return try CLISocket.readFrame(fd, maximumSize: ControlProtocol.maximumResponseSize)
    }
}

private func frame(_ payload: Data, declaredLength: UInt32? = nil) -> Data {
    var length = (declaredLength ?? UInt32(payload.count)).bigEndian
    return Data(bytes: &length, count: 4) + payload
}

/// Echoes the request and counts calls, like Vitrin's recorder.
@MainActor private final class Recorder {
    var requests: [Data] = []
    var delay: Duration = .zero

    func server(path: String, verifyPeer: @escaping CLIPeerVerifier = CLIPeerVerification.verify) -> CLIServer {
        CLIServer(socketPath: { path }, verifyPeer: verifyPeer) { [self] data in
            requests.append(data)
            if delay != .zero { try? await Task.sleep(for: delay) }
            return Data("echo:".utf8) + data
        }
    }
}

/// Serialized: each test owns a listening socket and waits on real I/O timeouts.
@Suite(.serialized) struct CLISocketTests {
    @MainActor @Test func roundTripWithRealPeerVerification() async throws {
        let dir = try TempDir()
        let path = try CLISocket.path(inDirectory: dir.path)
        let recorder = Recorder()
        let server = recorder.server(path: path)
        #expect(server.start())
        defer { server.stop() }

        var info = stat()
        #expect(lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600)

        let answer = try await exchange(Data("hello".utf8), path: path)
        #expect(String(decoding: answer, as: UTF8.self) == "echo:hello")
        #expect(try await exchange(Data(), path: path) == Data("echo:".utf8)) // empty frames work
        #expect(recorder.requests.count == 2)

        server.stop()
        #expect(lstat(path, &info) != 0)
        await #expect(throws: CLITransportError.notRunning) { try await exchange(Data("x".utf8), path: path) }
    }

    @MainActor @Test func asyncHandlerMayTakeAWhile() async throws {
        let dir = try TempDir()
        let path = try CLISocket.path(inDirectory: dir.path)
        let recorder = Recorder()
        recorder.delay = .milliseconds(800)
        let server = recorder.server(path: path)
        #expect(server.start())
        defer { server.stop() }
        let answer = try await exchange(Data("slow".utf8), path: path)
        #expect(String(decoding: answer, as: UTF8.self) == "echo:slow")
        // The main actor stays free while the handler waits: two concurrent requests overlap.
        let started = Date()
        async let a = exchange(Data("1".utf8), path: path)
        async let b = exchange(Data("2".utf8), path: path)
        _ = try await (a, b)
        #expect(Date().timeIntervalSince(started) < 1.5)
    }

    @MainActor @Test func rejectedPeerGetsNoData() async throws {
        let dir = try TempDir()
        let path = try CLISocket.path(inDirectory: dir.path)
        let recorder = Recorder()
        let server = recorder.server(path: path, verifyPeer: { _ in false })
        #expect(server.start())
        defer { server.stop() }
        await #expect(throws: CLITransportError.closed) { try await exchange(Data("x".utf8), path: path) }
        #expect(recorder.requests.isEmpty)
    }

    @MainActor @Test func clientRejectsUnverifiedServer() async throws {
        let dir = try TempDir()
        let path = try CLISocket.path(inDirectory: dir.path)
        let recorder = Recorder()
        let server = recorder.server(path: path)
        #expect(server.start())
        defer { server.stop() }
        await #expect(throws: CLITransportError.peerRejected) { try await exchange(Data("x".utf8), path: path, verifyPeer: { _ in false }) }
        #expect(recorder.requests.isEmpty)
    }

    @MainActor @Test func oversizedRequest() async throws {
        let dir = try TempDir()
        let path = try CLISocket.path(inDirectory: dir.path)
        let recorder = Recorder()
        let server = recorder.server(path: path)
        #expect(server.start())
        defer { server.stop() }
        let answer = try await sendRaw(frame(Data(), declaredLength: UInt32(ControlProtocol.maximumRequestSize + 1)), path: path)
        let response = try ControlProtocol.decode(ControlResponse.self, from: answer)
        #expect(!response.ok && response.error?.message == "Control request too large.")
        await #expect(throws: CLITransportError.oversizedPayload) { try await exchange(Data(count: ControlProtocol.maximumRequestSize + 1), path: path) }
        #expect(recorder.requests.isEmpty)
    }

    @MainActor @Test func socketPathChecks() throws {
        let open = try TempDir()
        chmod(open.path, 0o755)
        #expect(throws: CLITransportError.unsafeDirectory(open.path)) { try CLISocket.path(inDirectory: open.path) }
        let groupWritable = try TempDir()
        chmod(groupWritable.path, 0o720)
        #expect(throws: CLITransportError.unsafeDirectory(groupWritable.path)) { try CLISocket.path(inDirectory: groupWritable.path) }
        #expect(throws: CLITransportError.unsafeDirectory("/no/such/dir")) { try CLISocket.path(inDirectory: "/no/such/dir") }
        #expect(throws: CLITransportError.unsafeDirectory("/")) { try CLISocket.path(inDirectory: "/") } // owned by root

        let good = try TempDir()
        #expect(try CLISocket.path(inDirectory: good.path) == good.path + "/kumanda.sock")
        #expect(try CLISocket.defaultPath(environment: [:]).hasSuffix("/kumanda.sock"))
        #expect(throws: CLITransportError.pathTooLong) { try CLISocket.address(for: "/" + String(repeating: "a", count: 104)) }

        let unsafeServer = CLIServer(socketPath: { try CLISocket.path(inDirectory: open.path) }, verifyPeer: { _ in true }) { _ in nil }
        #expect(!unsafeServer.start())
    }

    @MainActor @Test func environmentOverride() throws {
        let good = try TempDir()
        let override = good.path + "/custom.sock"
        #expect(try CLISocket.defaultPath(environment: ["KUMANDA_SOCKET": override]) == override)
        #expect(CLISocket.isOverridden(environment: ["KUMANDA_SOCKET": override]))
        #expect(!CLISocket.isOverridden(environment: [:]))
        #expect(!CLISocket.isOverridden(environment: ["KUMANDA_SOCKET": ""]))
        #expect(try CLISocket.defaultPath(environment: ["KUMANDA_SOCKET": ""]).hasSuffix("/kumanda.sock"))
        // The override gets the same directory safety check as the default.
        let open = try TempDir()
        chmod(open.path, 0o755)
        #expect(throws: CLITransportError.unsafeDirectory(open.path)) { try CLISocket.defaultPath(environment: ["KUMANDA_SOCKET": open.path + "/k.sock"]) }
    }

    @MainActor @Test func serverReplacesOnlyStaleSockets() async throws {
        let dir = try TempDir()
        let path = try CLISocket.path(inDirectory: dir.path)

        // A regular file at the path is never removed.
        #expect(FileManager.default.createFile(atPath: path, contents: Data("keep".utf8)))
        #expect(!Recorder().server(path: path).start())
        #expect(FileManager.default.contents(atPath: path) == Data("keep".utf8))
        unlink(path)

        // A stale socket (nobody listening) is replaced.
        let stale = try CLISocket.makeSocket()
        #expect(try CLISocket.withSockaddr(path) { bind(stale, $0, $1) } == 0)
        close(stale)
        let server = Recorder().server(path: path)
        #expect(server.start())
        defer { server.stop() }
        #expect(try await exchange(Data("a".utf8), path: path) == Data("echo:a".utf8))

        // A live Kumanda is not taken over.
        #expect(!Recorder().server(path: path).start())
        #expect(try await exchange(Data("b".utf8), path: path) == Data("echo:b".utf8))

        // A listener that is not Kumanda is replaced.
        let replacement = Recorder().server(path: path, verifyPeer: { _ in false })
        #expect(replacement.start())
        replacement.stop()
    }

    @Test func acceptFailureClassification() {
        #expect(CLIAcceptFailure(errno: EAGAIN) == .drained)
        #expect(CLIAcceptFailure(errno: EWOULDBLOCK) == .drained)
        #expect(CLIAcceptFailure(errno: EINTR) == .retry)
        #expect(CLIAcceptFailure(errno: ECONNABORTED) == .retry)
        for code in [EMFILE, ENFILE, ENOBUFS, ENOMEM, EBADF] { #expect(CLIAcceptFailure(errno: code) == .backOff) }
        #expect(CLIAcceptFailure.backOffMicroseconds >= 100_000)
    }
}
