import Foundation

/// The parts of `tailscale status --json` Kumanda needs.
public struct TailscaleStatus: Equatable, Sendable {
    /// `Running`, `NeedsLogin`, `Stopped`, `Starting`, …
    public let backendState: String
    /// This machine's MagicDNS name without the trailing dot (e.g. `example-mac.tail0000.ts.net`).
    public let dnsName: String?
    /// The login of the user who owns this node (`User[Self.UserID].LoginName`).
    public let selfLogin: String?
    public let magicDNSSuffix: String?
    /// Names Tailscale can issue HTTPS certificates for; empty when HTTPS is not enabled for the tailnet.
    public let certDomains: [String]

    public var isRunning: Bool { backendState == "Running" }

    /// True when `dnsName` is in `certDomains`, i.e. `tailscale serve --https` can get a certificate.
    public var canServeHTTPS: Bool {
        guard let dnsName else { return false }
        return certDomains.contains { $0.caseInsensitiveCompare(dnsName) == .orderedSame }
    }

    public init(backendState: String, dnsName: String?, selfLogin: String?, magicDNSSuffix: String?, certDomains: [String]) {
        self.backendState = backendState
        self.dnsName = dnsName
        self.selfLogin = selfLogin
        self.magicDNSSuffix = magicDNSSuffix
        self.certDomains = certDomains
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case invalidJSON
        public var description: String { "unexpected output from 'tailscale status --json'" }
    }

    private struct Raw: Decodable {
        struct SelfNode: Decodable {
            var DNSName: String?
            var UserID: Int?
        }
        struct UserRecord: Decodable { var LoginName: String? }
        struct Tailnet: Decodable { var MagicDNSSuffix: String? }
        var BackendState: String?
        var `Self`: SelfNode?
        var User: [String: UserRecord]?
        var MagicDNSSuffix: String?
        var CurrentTailnet: Tailnet?
        var CertDomains: [String]?
    }

    /// Parses the JSON; unknown fields are ignored and missing ones become nil.
    public static func parse(_ data: Data) throws -> TailscaleStatus {
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { throw ParseError.invalidJSON }
        var dns = raw.Self?.DNSName?.trimmingCharacters(in: .whitespacesAndNewlines)
        while let current = dns, current.hasSuffix(".") { dns = String(current.dropLast()) }
        if dns?.isEmpty == true { dns = nil }
        var login: String?
        if let userID = raw.Self?.UserID {
            login = raw.User?[String(userID)]?.LoginName
        }
        var suffix = raw.MagicDNSSuffix ?? raw.CurrentTailnet?.MagicDNSSuffix
        if suffix?.isEmpty == true { suffix = nil }
        return TailscaleStatus(
            backendState: raw.BackendState ?? "Unknown",
            dnsName: dns,
            selfLogin: login,
            magicDNSSuffix: suffix,
            certDomains: raw.CertDomains ?? []
        )
    }
}
