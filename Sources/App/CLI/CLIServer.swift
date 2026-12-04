import Foundation
import KumandaCore

/// Answers one request frame with one response frame; runs on the main actor.
typealias CLIHandler = @MainActor @Sendable (Data) async -> Data?

/// The app side of the control socket. Retain it until `stop()`.
@MainActor
final class CLIServer {
    private let socketPath: () throws -> String
    private let verifyPeer: CLIPeerVerifier
    private let handler: CLIHandler
    private var listener: CLIListener?

    convenience init(handler: @escaping CLIHandler) {
        self.init(socketPath: { try CLISocket.defaultPath() }, verifyPeer: CLIPeerVerification.verify, handler: handler)
    }

    /// Tests inject the socket path and the peer check.
    init(socketPath: @escaping () throws -> String, verifyPeer: @escaping CLIPeerVerifier, handler: @escaping CLIHandler) {
        self.socketPath = socketPath
        self.verifyPeer = verifyPeer
        self.handler = handler
    }

    var isListening: Bool { listener != nil }

    /// Returns false when the socket cannot be used (unsafe directory, or another Kumanda already serves it).
    func start() -> Bool {
        if listener != nil { return true }
        guard let path = try? socketPath() else { return false }
        let handler = self.handler
        let listener = CLIListener(path: path, verifyPeer: verifyPeer) { data in await handler(data) }
        guard listener.start() else { return false }
        self.listener = listener
        CLIPeerVerification.warmUp()
        return true
    }

    func stop() {
        listener?.stop()
        listener = nil
    }

    deinit { listener?.stop() }
}

/// What a failed `accept` on the non-blocking listening socket means for the accept loop.
enum CLIAcceptFailure: Equatable {
    /// No more pending connections; wait for the read source to fire again.
    case drained
    /// This one attempt failed (interrupted, or the client already gave up); try the next connection.
    case retry
    /// Accepting can't work right now (out of file descriptors or memory); pause before trying again.
    case backOff

    static let backOffMicroseconds: useconds_t = 250_000

    init(errno code: Int32) {
        switch code {
        case EAGAIN, EWOULDBLOCK: self = .drained
        case EINTR, ECONNABORTED: self = .retry
        default: self = .backOff
        }
    }
}

/// Owns the listening socket. Accepting runs on a private queue and each connection on its own
/// work item, so slow clients never block the main thread or each other beyond the I/O timeouts.
private final class CLIListener: @unchecked Sendable {
    typealias Responder = @Sendable (Data) async -> Data?

    private static let maximumConnections = 8
    private let path: String
    private let verifyPeer: CLIPeerVerifier
    private let respond: Responder
    private let acceptQueue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.cli.accept")
    private let connectionQueue = DispatchQueue(label: "io.github.ozanhakantunca.kumanda.cli.connection", attributes: .concurrent)
    private let lock = NSLock()
    private var activeConnections = 0
    private var source: DispatchSourceRead?

    init(path: String, verifyPeer: @escaping CLIPeerVerifier, respond: @escaping Responder) {
        self.path = path
        self.verifyPeer = verifyPeer
        self.respond = respond
    }

    func start() -> Bool {
        // A running Kumanda already serves the path: leave it alone. Any other listener is replaced.
        if let probe = try? CLISocket.connect(to: path) {
            let isKumanda = verifyPeer(probe)
            close(probe)
            if isKumanda { return false }
        }
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0 else { return false }
        }
        guard let fd = try? CLISocket.makeSocket() else { return false }
        let bound = (try? CLISocket.withSockaddr(path) { bind(fd, $0, $1) }) == 0
        guard bound, chmod(path, 0o600) == 0, listen(fd, 16) == 0,
              fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0
        else {
            close(fd)
            if bound { unlink(path) }
            return false
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
        return true
    }

    func stop() {
        guard let source else { return }
        source.cancel()
        self.source = nil
        unlink(path)
    }

    private func acceptPending(on listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else {
                switch CLIAcceptFailure(errno: errno) {
                case .drained: return
                case .retry: continue
                case .backOff:
                    // The connection stays pending, so the read source fires again at once: without a
                    // pause this queue would spin until descriptors are free again.
                    usleep(CLIAcceptFailure.backOffMicroseconds)
                    return
                }
            }
            CLISocket.prepare(fd)
            guard reserveConnection() else { close(fd); continue }
            connectionQueue.async { self.serve(fd) }
        }
    }

    private func serve(_ fd: Int32) {
        guard verifyPeer(fd) else { finish(fd); return } // rejected peers get no data
        let reply: Data?
        do {
            let request = try CLISocket.readFrame(fd, maximumSize: ControlProtocol.maximumRequestSize)
            // The handler may take a while (it can ask Tailscale); the connection thread is free meanwhile.
            Task {
                let response = await self.respond(request)
                self.connectionQueue.async { self.write(response, to: fd) }
            }
            return
        } catch CLITransportError.oversizedPayload {
            reply = try? ControlProtocol.encode(ControlResponse.failure(.failure, "Control request too large."))
        } catch {
            reply = nil
        }
        write(reply, to: fd)
    }

    private func write(_ response: Data?, to fd: Int32) {
        if let response { try? CLISocket.writeFrame(fd, response, maximumSize: ControlProtocol.maximumResponseSize) }
        finish(fd)
    }

    private func finish(_ fd: Int32) {
        close(fd)
        lock.lock()
        activeConnections -= 1
        lock.unlock()
    }

    private func reserveConnection() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeConnections < Self.maximumConnections else { return false }
        activeConnections += 1
        return true
    }
}
