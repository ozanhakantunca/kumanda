import Foundation

// The control protocol between `kumanda <command>` (the CLI process) and the running app.
//
// Transport (Sources/App/CLI/CLISocket.swift): a Unix stream socket; each message is one frame = 4-byte
// big-endian length + UTF-8 JSON. One request frame, one response frame, then the connection closes.
// Requests and responses below are the JSON payloads. Tokens never appear in any response except the
// single `url` of a freshly created link.

public enum ControlProtocol {
    public static let version = 1
    public static let maximumRequestSize = 65_536
    public static let maximumResponseSize = 1_048_576

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case link, links, revoke, status, setup, open
        case loginItem = "login-item"
    }

    /// Protocol version of the sender; the app rejects a different one with a clear message.
    public var v: Int = ControlProtocol.version
    public var command: Command
    /// `link`: nil means the configured default.
    public var ttl: LinkTTL?
    /// `link`: nil means `.control`.
    public var mode: LinkMode?
    public var label: String?
    /// `revoke <id>`
    public var id: String?
    /// `revoke --all`
    public var all: Bool?
    /// `setup --port`
    public var port: Int?
    /// `setup --remove`
    public var remove: Bool?
    /// `login-item on|off`; nil only reports the state.
    public var enable: Bool?

    public init(
        command: Command, ttl: LinkTTL? = nil, mode: LinkMode? = nil, label: String? = nil,
        id: String? = nil, all: Bool? = nil, port: Int? = nil, remove: Bool? = nil, enable: Bool? = nil
    ) {
        self.command = command
        self.ttl = ttl
        self.mode = mode
        self.label = label
        self.id = id
        self.all = all
        self.port = port
        self.remove = remove
        self.enable = enable
    }

    public struct Invalid: Error, Equatable {}

    /// Rejects requests whose fields do not belong to their command.
    public func validate() throws {
        func only(_ allowed: Set<String>) throws {
            let present: [(String, Bool)] = [
                ("ttl", ttl != nil), ("mode", mode != nil), ("label", label != nil), ("id", id != nil),
                ("all", all != nil), ("port", port != nil), ("remove", remove != nil), ("enable", enable != nil),
            ]
            for (name, isSet) in present where isSet && !allowed.contains(name) { throw Invalid() }
        }
        switch command {
        case .link: try only(["ttl", "mode", "label"])
        case .links, .status, .open: try only([])
        case .loginItem: try only(["enable"])
        case .revoke:
            try only(["id", "all"])
            guard (id != nil) != (all == true), id?.isEmpty != true else { throw Invalid() }
        case .setup:
            try only(["port", "remove"])
            if let port, !(1...65535).contains(port) { throw Invalid() }
        }
    }
}

public struct ControlFailure: Codable, Equatable, Sendable {
    /// Maps to the CLI exit code.
    public enum Kind: String, Codable, Sendable {
        /// Exit 64.
        case usage
        /// Exit 3.
        case permission
        /// Exit 4.
        case tailscale
        /// Exit 1.
        case failure
    }

    public var kind: Kind
    /// English, ready to show to the user as is: says what is wrong and what to do.
    public var message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }
}

/// A link in a response. `url` is present only for a link that was just created.
public struct LinkReport: Codable, Equatable, Sendable {
    public var id: String
    public var mode: LinkMode
    public var label: String?
    public var createdAt: Date?
    public var expiresAt: Date?
    public var url: String?

    public init(id: String, mode: LinkMode, label: String?, createdAt: Date? = nil, expiresAt: Date?, url: String? = nil) {
        self.id = id
        self.mode = mode
        self.label = label
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.url = url
    }

    public init(_ link: Link, url: String? = nil) {
        self.init(id: link.id, mode: link.mode, label: link.label, createdAt: link.createdAt, expiresAt: link.expiresAt, url: url)
    }
}

/// How ready the Tailscale side is. Raw values are the `kumanda status` spellings.
public enum TailscaleReadiness: String, Codable, Sendable {
    case ready
    case notInstalled = "not-installed"
    case notRunning = "not-running"
    case httpsDisabled = "https-disabled"
    case notConfigured = "not-configured"
    case portInUse = "port-in-use"
    case funnelEnabled = "funnel-enabled"
    case error
}

public struct StatusReport: Codable, Equatable, Sendable {
    public struct PermissionState: Codable, Equatable, Sendable {
        public var name: String
        public var granted: Bool
        public init(name: String, granted: Bool) {
            self.name = name
            self.granted = granted
        }
    }

    public struct TailscaleState: Codable, Equatable, Sendable {
        public var cliPath: String?
        public var dnsName: String?
        public var serve: TailscaleReadiness
        public var servePort: Int
        /// Human-readable explanation when `serve` is not `ready`.
        public var detail: String?
        public init(cliPath: String?, dnsName: String?, serve: TailscaleReadiness, servePort: Int, detail: String?) {
            self.cliPath = cliPath
            self.dnsName = dnsName
            self.serve = serve
            self.servePort = servePort
            self.detail = detail
        }
    }

    public var version: String
    public var permissions: [PermissionState]
    public var tailscale: TailscaleState
    public var activeLinks: Int
    public var viewers: Int
    public var capture: String

    public init(version: String, permissions: [PermissionState], tailscale: TailscaleState, activeLinks: Int, viewers: Int, capture: String) {
        self.version = version
        self.permissions = permissions
        self.tailscale = tailscale
        self.activeLinks = activeLinks
        self.viewers = viewers
        self.capture = capture
    }

    public var missingPermissions: [String] { permissions.filter { !$0.granted }.map(\.name) }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var error: ControlFailure?
    public var link: LinkReport?
    public var links: [LinkReport]?
    public var status: StatusReport?
    public var revoked: Int?
    /// A short informational sentence (printed on stderr by the CLI).
    public var message: String?

    public init(
        ok: Bool = true, error: ControlFailure? = nil, link: LinkReport? = nil, links: [LinkReport]? = nil,
        status: StatusReport? = nil, revoked: Int? = nil, message: String? = nil
    ) {
        self.ok = ok
        self.error = error
        self.link = link
        self.links = links
        self.status = status
        self.revoked = revoked
        self.message = message
    }

    public static func failure(_ kind: ControlFailure.Kind, _ message: String) -> ControlResponse {
        ControlResponse(ok: false, error: ControlFailure(kind: kind, message: message))
    }
}
