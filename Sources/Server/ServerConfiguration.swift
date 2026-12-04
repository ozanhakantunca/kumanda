import Foundation
import KumandaCore

// Public API of KumandaServer.

public struct ServerConfiguration: Sendable {
    /// Must be a loopback address; `start()` refuses anything else.
    public var host = "127.0.0.1"
    public var port = 47800
    /// `Tailscale-User-Login` values allowed in (compared case-insensitively).
    public var allowedLogins: Set<String>
    /// false only in tests / local development.
    public var requireTailscaleIdentity = true

    public init(allowedLogins: Set<String>) {
        self.allowedLogins = allowedLogins
    }
}

public struct LinkGrant: Sendable, Equatable {
    public let linkID: String
    public let mode: LinkMode
    public let expiresAt: Date?

    public init(linkID: String, mode: LinkMode, expiresAt: Date?) {
        self.linkID = linkID
        self.mode = mode
        self.expiresAt = expiresAt
    }
}

public protocol LinkAuthority: Sendable {
    /// nil = unknown, expired or revoked.
    func grant(forToken token: String) -> LinkGrant?
    func isValid(linkID: String) -> Bool
}

public struct SessionInfo: Sendable {
    /// Random per-WebSocket id (not the cookie value).
    public let id: String
    public let linkID: String
    public let login: String?
    public let userAgent: String
    public let mode: LinkMode
    public let connectedAt: Date

    public init(id: String, linkID: String, login: String?, userAgent: String, mode: LinkMode, connectedAt: Date) {
        self.id = id
        self.linkID = linkID
        self.login = login
        self.userAgent = userAgent
        self.mode = mode
        self.connectedAt = connectedAt
    }
}

public enum SessionEvent: Sendable {
    case connected(SessionInfo)
    case disconnected(SessionInfo)
}

public enum KumandaServerError: Error, LocalizedError, Equatable {
    case nonLoopbackHost(String)
    case alreadyRunning
    case webResourcesMissing
    case stoppedBeforeListening

    public var errorDescription: String? {
        switch self {
        case .nonLoopbackHost(let host):
            "Kumanda's server only listens on a loopback address (127.0.0.1); refusing to listen on \(host)."
        case .alreadyRunning:
            "Kumanda's server is already running."
        case .webResourcesMissing:
            "Kumanda's web client files are missing from the app bundle. Reinstall Kumanda."
        case .stoppedBeforeListening:
            "Kumanda's server stopped before it started listening. Another process may be using the port."
        }
    }
}
