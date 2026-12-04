import Foundation
import KumandaCore

/// Decides whether the process on the other end of a connected socket may talk to us.
typealias CLIPeerVerifier = @Sendable (Int32) -> Bool

enum CLITransportError: Error, Equatable {
    case unsafeDirectory(String)
    case pathTooLong
    case notRunning
    case peerRejected
    case timedOut
    case closed
    case oversizedPayload
    case system(Int32)

    var message: String {
        switch self {
        case .unsafeDirectory(let path):
            return "Refusing to use \(path) for the Kumanda control socket: it must belong to you and allow no group or other access."
        case .pathTooLong: return "The Kumanda control socket path is too long."
        case .notRunning: return "Kumanda is not running. Open Kumanda.app and try again."
        case .peerRejected:
            return "The process serving the Kumanda control socket is not this copy of Kumanda; refusing to talk to it."
        case .timedOut, .closed:
            return "Could not reach the running Kumanda (request timed out or connection closed). A different Kumanda build may be running; quit it and try again."
        case .oversizedPayload: return "Invalid control message: too large."
        case .system(let code): return "Could not reach the running Kumanda (\(String(cString: strerror(code))))."
        }
    }
}

/// Unix domain stream socket between the `kumanda` CLI and the running app.
/// Frames are a 4-byte big-endian length followed by JSON (see ControlProtocol in KumandaCore).
enum CLISocket {
    static let fileName = "kumanda.sock"
    static let environmentKey = "KUMANDA_SOCKET"
    /// Per read or write of one frame. Generous, because the first signature check of a process is slow.
    static let timeout: TimeInterval = 5

    /// True when `KUMANDA_SOCKET` points the CLI somewhere else (tests, a second instance). The CLI never
    /// auto-starts the installed app in that case, because the app would not listen there.
    static func isOverridden(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !(environment[environmentKey] ?? "").isEmpty
    }

    /// `KUMANDA_SOCKET` if set, else `<DARWIN_USER_TEMP_DIR>/kumanda.sock`. confstr is used instead of
    /// TMPDIR, which callers control. The directory must be ours with no group/other access either way.
    static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        if let override = environment[environmentKey], !override.isEmpty {
            let directory = (override as NSString).deletingLastPathComponent
            try requireSafeDirectory(directory.isEmpty ? "." : directory)
            _ = try address(for: override)
            return override
        }
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 0 else { throw CLITransportError.system(errno) }
        var buffer = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, length) > 0 else { throw CLITransportError.system(errno) }
        return try path(inDirectory: String(cString: buffer))
    }

    private static func requireSafeDirectory(_ directory: String) throws {
        var info = stat()
        guard stat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw CLITransportError.unsafeDirectory(directory) }
    }

    /// The socket path inside `directory`, which must be a directory owned by us with no group/other bits.
    static func path(inDirectory directory: String) throws -> String {
        try requireSafeDirectory(directory)
        let path = (directory.hasSuffix("/") ? directory : directory + "/") + fileName
        _ = try address(for: path)
        return path
    }

    static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(0), bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw CLITransportError.pathTooLong
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func withSockaddr<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = try address(for: path)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// A blocking, close-on-exec stream socket that never raises SIGPIPE.
    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CLITransportError.system(errno) }
        prepare(fd)
        return fd
    }

    static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setTimeout(fd, SO_SNDTIMEO, timeout)
        setTimeout(fd, SO_RCVTIMEO, timeout)
    }

    private static func setTimeout(_ fd: Int32, _ option: Int32, _ seconds: TimeInterval) {
        let clamped = max(seconds, 0.001)
        var value = timeval(tv_sec: Int(clamped), tv_usec: Int32((clamped - clamped.rounded(.down)) * 1_000_000))
        _ = setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Connects to `path`; a missing socket or refused connection means the app is not running.
    static func connect(to path: String) throws -> Int32 {
        let fd = try makeSocket()
        let result = try withSockaddr(path) { Darwin.connect(fd, $0, $1) }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw code == ENOENT || code == ECONNREFUSED ? CLITransportError.notRunning : CLITransportError.system(code)
        }
        return fd
    }

    /// Client side: connect, verify the server, send one request and read one response. The app may need a
    /// while to answer (it asks Tailscale), so the response gets `responseTimeout`.
    static func exchange(_ request: Data, path: String, verifyPeer: CLIPeerVerifier, responseTimeout: TimeInterval = 30) throws -> Data {
        let fd = try connect(to: path)
        defer { close(fd) }
        guard verifyPeer(fd) else { throw CLITransportError.peerRejected }
        try writeFrame(fd, request, maximumSize: ControlProtocol.maximumRequestSize)
        return try readFrame(fd, maximumSize: ControlProtocol.maximumResponseSize, timeout: responseTimeout)
    }

    // MARK: Framing

    static func writeFrame(_ fd: Int32, _ payload: Data, maximumSize: Int) throws {
        guard payload.count <= maximumSize else { throw CLITransportError.oversizedPayload }
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        let deadline = Date().addingTimeInterval(timeout)
        try frame.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try checkDeadline(fd, SO_SNDTIMEO, deadline)
                let sent = send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if sent < 0 {
                    if errno == EINTR { continue }
                    throw failure(errno)
                }
                offset += sent
            }
        }
    }

    /// Reads one frame within `timeout` overall, so a client trickling bytes cannot hold the connection.
    static func readFrame(_ fd: Int32, maximumSize: Int, timeout: TimeInterval = CLISocket.timeout) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        let header = try read(fd, count: 4, deadline: deadline)
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length <= maximumSize else { throw CLITransportError.oversizedPayload }
        return try read(fd, count: length, deadline: deadline)
    }

    private static func read(_ fd: Int32, count: Int, deadline: Date) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            while offset < count {
                try checkDeadline(fd, SO_RCVTIMEO, deadline)
                let received = recv(fd, raw.baseAddress! + offset, count - offset, 0)
                if received < 0 {
                    if errno == EINTR { continue }
                    throw failure(errno)
                }
                if received == 0 { throw CLITransportError.closed }
                offset += received
            }
        }
        return data
    }

    private static func failure(_ code: Int32) -> CLITransportError {
        switch code {
        case EAGAIN: return .timedOut
        case EPIPE, ECONNRESET: return .closed
        default: return .system(code)
        }
    }

    private static func checkDeadline(_ fd: Int32, _ option: Int32, _ deadline: Date) throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw CLITransportError.timedOut }
        setTimeout(fd, option, remaining)
    }
}
