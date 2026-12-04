import Foundation

/// What a `tailscale serve` HTTPS port currently does, from Kumanda's point of view.
public enum ServeState: Equatable, Sendable {
    /// Nothing is served on the port.
    case notServed
    /// The port proxies to `127.0.0.1:<internalPort>` (and only that).
    case ours
    /// The port is used by something else; `description` says what (a proxy target, a TCP forward, …).
    /// Kumanda never changes such an entry.
    case foreign(description: String)
    /// The port is ours but Tailscale Funnel exposes it to the public internet. Kumanda refuses to use it.
    case funnelEnabled
}

/// Parsed `tailscale serve status --json`: which ports are served and where they point.
public struct ServeConfig: Equatable, Sendable {
    public enum HandlerKind: Equatable, Sendable {
        case proxy(String)
        case other(String)
    }

    public struct Handler: Equatable, Sendable {
        public let path: String
        public let kind: HandlerKind
    }

    public struct Entry: Equatable, Sendable {
        public let port: Int
        public let host: String?
        public let isHTTPS: Bool
        /// Set for raw TCP forwarding entries.
        public let tcpForward: String?
        public let handlers: [Handler]
        public let funnel: Bool
    }

    public let entries: [Int: Entry]

    public init(entries: [Int: Entry] = [:]) { self.entries = entries }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case invalidJSON
        public var description: String { "unexpected output from 'tailscale serve status --json'" }
    }

    private struct Raw: Decodable {
        struct TCP: Decodable {
            var HTTPS: Bool?
            var HTTP: Bool?
            var TCPForward: String?
        }
        struct Web: Decodable {
            struct HandlerRaw: Decodable {
                var Proxy: String?
                var Path: String?
                var Text: String?
                var Redirect: String?
            }
            var Handlers: [String: HandlerRaw]?
        }
        var TCP: [String: TCP]?
        var Web: [String: Web]?
        var AllowFunnel: [String: Bool]?
    }

    /// An empty output (nothing configured) parses as an empty config.
    public static func parse(_ data: Data) throws -> ServeConfig {
        let trimmed = data.filter { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }
        if trimmed.isEmpty { return ServeConfig() }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { throw ParseError.invalidJSON }

        struct Draft {
            var host: String?
            var isHTTPS = false
            var tcpForward: String?
            var handlers: [Handler] = []
            var funnel = false
        }
        var drafts: [Int: Draft] = [:]

        for (key, tcp) in raw.TCP ?? [:] {
            guard let port = Int(key) else { continue }
            var draft = drafts[port] ?? Draft()
            draft.isHTTPS = tcp.HTTPS ?? false
            draft.tcpForward = tcp.TCPForward
            drafts[port] = draft
        }
        for (key, web) in raw.Web ?? [:] {
            guard let (host, port) = split(hostPort: key) else { continue }
            var draft = drafts[port] ?? Draft()
            draft.host = host
            for (path, handler) in (web.Handlers ?? [:]).sorted(by: { $0.key < $1.key }) {
                if let proxy = handler.Proxy {
                    draft.handlers.append(Handler(path: path, kind: .proxy(proxy)))
                } else if let directory = handler.Path {
                    draft.handlers.append(Handler(path: path, kind: .other("file path \(directory)")))
                } else if handler.Text != nil {
                    draft.handlers.append(Handler(path: path, kind: .other("static text")))
                } else if let redirect = handler.Redirect {
                    draft.handlers.append(Handler(path: path, kind: .other("redirect to \(redirect)")))
                } else {
                    draft.handlers.append(Handler(path: path, kind: .other("unknown handler")))
                }
            }
            drafts[port] = draft
        }
        for (key, enabled) in raw.AllowFunnel ?? [:] where enabled {
            guard let (_, port) = split(hostPort: key) else { continue }
            var draft = drafts[port] ?? Draft()
            draft.funnel = true
            drafts[port] = draft
        }
        return ServeConfig(entries: drafts.reduce(into: [:]) { result, pair in
            result[pair.key] = Entry(
                port: pair.key, host: pair.value.host, isHTTPS: pair.value.isHTTPS,
                tcpForward: pair.value.tcpForward, handlers: pair.value.handlers, funnel: pair.value.funnel
            )
        })
    }

    private static func split(hostPort: String) -> (String, Int)? {
        guard let colon = hostPort.lastIndex(of: ":"), let port = Int(hostPort[hostPort.index(after: colon)...]) else { return nil }
        return (String(hostPort[..<colon]), port)
    }

    // MARK: Queries

    public func entry(port: Int) -> Entry? { entries[port] }

    /// Classifies `port` relative to Kumanda's internal port.
    public func state(forPort port: Int, internalPort: Int) -> ServeState {
        guard let entry = entries[port] else { return .notServed }
        if let forward = entry.tcpForward { return .foreign(description: "TCP forward to \(forward)") }
        if entry.handlers.isEmpty { return .notServed } // a stale TCP stub that serves nothing
        var allOurs = true
        var firstOther: String?
        for handler in entry.handlers {
            switch handler.kind {
            case .proxy(let target) where handler.path == "/" && Self.isLoopbackProxy(target, port: internalPort):
                continue
            case .proxy(let target):
                allOurs = false
                firstOther = firstOther ?? target
            case .other(let description):
                allOurs = false
                firstOther = firstOther ?? description
            }
        }
        guard allOurs else { return .foreign(description: firstOther ?? "another handler") }
        return entry.funnel ? .funnelEnabled : .ours
    }

    /// True if `target` is `http://127.0.0.1:<port>` (also `localhost`, optional trailing slash).
    public static func isLoopbackProxy(_ target: String, port: Int) -> Bool {
        var text = target.trimmingCharacters(in: .whitespaces)
        if !text.contains("://") { text = "http://" + text }
        guard let components = URLComponents(string: text), components.scheme == "http",
              let host = components.host, host == "127.0.0.1" || host == "localhost",
              components.port == port,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.user == nil
        else { return false }
        return true
    }
}
