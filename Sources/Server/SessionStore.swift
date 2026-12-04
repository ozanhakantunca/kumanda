import Foundation
import KumandaCore

/// A browser session created by `GET /l/:token`. It lives until its link expires or is revoked.
struct HTTPSession: Sendable, Equatable {
    let linkID: String
    let mode: LinkMode
    let expiresAt: Date?
    let createdAt: Date

    func isExpired(at now: Date) -> Bool {
        if let expiresAt { return expiresAt <= now }
        return false
    }
}

/// Server-side session table, keyed by the SHA-256 of the cookie value (the plain id only ever
/// exists in the Set-Cookie header and the browser).
final class SessionStore: Sendable {
    static let cookieName = "kumanda_session"
    /// Max-Age for permanent links.
    static let permanentMaxAge = 365 * 24 * 60 * 60
    /// Oldest sessions are evicted beyond this many (each valid link visit creates one).
    let capacity: Int

    private let sessions = Locked<[String: HTTPSession]>([:])

    init(capacity: Int = 512) {
        self.capacity = capacity
    }

    /// Creates a session for a validated link and returns the cookie value.
    func create(for grant: LinkGrant, now: Date = Date()) -> (cookieValue: String, session: HTTPSession) {
        let id = SecureRandom.id()
        let session = HTTPSession(linkID: grant.linkID, mode: grant.mode, expiresAt: grant.expiresAt, createdAt: now)
        sessions.withLock { table in
            table[SecureRandom.digest(id)] = session
            if table.count > capacity {
                let excess = table.count - capacity
                for (key, _) in table.sorted(by: { $0.value.createdAt < $1.value.createdAt }).prefix(excess) {
                    table[key] = nil
                }
            }
        }
        return (id, session)
    }

    /// The session for a cookie value, if it exists and has not expired. Link validity is checked by the caller.
    func lookup(cookieValue: String, now: Date = Date()) -> HTTPSession? {
        let key = SecureRandom.digest(cookieValue)
        return sessions.withLock { table in
            guard let s = table[key] else { return nil }
            if s.isExpired(at: now) {
                table[key] = nil
                return nil
            }
            return s
        }
    }

    func remove(linkID: String) {
        sessions.withLock { $0 = $0.filter { $0.value.linkID.caseInsensitiveCompare(linkID) != .orderedSame } }
    }

    func removeAll() {
        sessions.withLock { $0.removeAll() }
    }

    /// Drops expired sessions and those whose link is no longer valid.
    func purge(now: Date = Date(), isLinkValid: (String) -> Bool) {
        let linkIDs = sessions.withLock { Set($0.values.map(\.linkID)) }
        let invalid = Set(linkIDs.filter { !isLinkValid($0) })
        sessions.withLock { table in
            table = table.filter { !$0.value.isExpired(at: now) && !invalid.contains($0.value.linkID) }
        }
    }

    var count: Int { sessions.withLock { $0.count } }

    /// `Set-Cookie` value. Max-Age runs until the link expires; permanent links get one year.
    static func setCookieHeader(value: String, expiresAt: Date?, now: Date = Date()) -> String {
        let maxAge: Int
        if let expiresAt {
            maxAge = max(1, Int(expiresAt.timeIntervalSince(now).rounded(.down)))
        } else {
            maxAge = permanentMaxAge
        }
        return "\(cookieName)=\(value); Path=/; Max-Age=\(maxAge); HttpOnly; Secure; SameSite=Strict"
    }

    /// Extracts our cookie from one or more `Cookie` header values.
    static func cookieValue(fromHeaders values: [String]) -> String? {
        for header in values {
            for part in header.split(separator: ";") {
                let pair = part.trimmingCharacters(in: .whitespaces)
                guard let eq = pair.firstIndex(of: "=") else { continue }
                if pair[..<eq] == cookieName {
                    let v = String(pair[pair.index(after: eq)...])
                    return v.isEmpty ? nil : v
                }
            }
        }
        return nil
    }
}
