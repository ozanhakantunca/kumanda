import CryptoKit
import Foundation
import Security

/// A link as the rest of the app sees it. The token itself is never part of it: the store keeps only a hash.
public struct Link: Codable, Equatable, Sendable {
    /// Public, non-secret, 8 base32 characters. Used by `revoke` and listings.
    public let id: String
    public let mode: LinkMode
    public let label: String?
    public let ttl: LinkTTL
    public let createdAt: Date
    /// nil for a permanent link.
    public let expiresAt: Date?

    public func isExpired(at date: Date) -> Bool {
        if let expiresAt { return expiresAt <= date }
        return false
    }
}

/// A freshly created link together with its plain token. This is the only time the token exists in memory
/// outside the person who requested it; callers must not log it.
public struct IssuedLink: Sendable {
    public let link: Link
    public let token: String
}

public enum LinkStoreError: Error, CustomStringConvertible {
    case randomFailure(Int32)
    case persistenceFailed(String)

    public var description: String {
        switch self {
        case .randomFailure(let status): "could not generate a random token (status \(status))"
        case .persistenceFailed(let reason): "could not save the link store: \(reason)"
        }
    }
}

/// File-backed link store.
///
/// - Storage: JSON at `defaultURL` (`~/Library/Application Support/Kumanda/links.json`), directory `0700`,
///   file `0600`, written atomically. Only the SHA-256 hash of each token is stored.
/// - Tokens: 128 random bits (`SecRandomCopyBytes`), base64url without padding (22 characters).
/// - Thread safety: a single `NSLock` guards all state, so the store is a plain `final class` that can be
///   called from any thread (the main actor today, server request handlers later). The lock is held across
///   the (small, local) file write, which keeps memory and disk in step.
/// - Revocation removes the entry, so `validate` returns nil for revoked links by construction.
/// - Corrupt file: the unreadable file is renamed to `links.json.corrupt` (kept for inspection) and the store
///   starts empty. That fails closed: no old link keeps working.
public final class LinkStore: @unchecked Sendable {
    public static let fileFormatVersion = 1
    public static let maximumLabelLength = 80

    private struct Record: Codable {
        var id: String
        var tokenHash: String // lowercase hex SHA-256
        var mode: LinkMode
        var label: String?
        var ttl: LinkTTL
        var createdAt: Date
        var expiresAt: Date?
    }

    private struct FileContents: Codable {
        var version: Int
        var links: [Record]
    }

    private struct Entry {
        var link: Link
        var hash: [UInt8]
    }

    private let fileURL: URL
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var entries: [Entry] = []

    /// `~/Library/Application Support/Kumanda/links.json`
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Kumanda/links.json")
    }

    /// - Parameters:
    ///   - fileURL: where the store lives (injectable for tests). Its directory is created `0700` on first write.
    ///   - now: the clock (injectable for tests).
    ///   - log: receives diagnostics; never receives tokens.
    public init(
        fileURL: URL = LinkStore.defaultURL,
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.fileURL = fileURL
        self.now = now
        self.log = log
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        purgeExpiredLocked()
    }

    // MARK: Public API

    /// Creates a link and returns it with its plain token (shown once, never stored).
    public func create(ttl: LinkTTL, mode: LinkMode, label: String? = nil) throws -> IssuedLink {
        let token = try Self.makeToken()
        let hash = Self.hash(of: token)
        lock.lock()
        defer { lock.unlock() }
        purgeExpiredLocked()
        let created = now()
        var id = try Self.makeID()
        while entries.contains(where: { $0.link.id == id }) { id = try Self.makeID() }
        let link = Link(
            id: id, mode: mode, label: Self.sanitize(label: label), ttl: ttl,
            createdAt: created, expiresAt: ttl.duration.map { created.addingTimeInterval($0) }
        )
        entries.append(Entry(link: link, hash: hash))
        do {
            try persistLocked()
        } catch {
            entries.removeLast()
            throw LinkStoreError.persistenceFailed("\(error)")
        }
        return IssuedLink(link: link, token: token)
    }

    /// The link for `token`, or nil if the token is unknown, malformed, revoked or expired.
    public func validate(token: String) -> Link? {
        guard Self.isWellFormed(token: token) else { return nil }
        let candidate = Self.hash(of: token)
        lock.lock()
        defer { lock.unlock() }
        purgeExpiredLocked()
        var found: Link?
        for entry in entries where Self.constantTimeEqual(entry.hash, candidate) {
            found = entry.link // no early exit: every entry is compared
        }
        return found
    }

    /// Active (unexpired) links, oldest first.
    public func list() -> [Link] {
        lock.lock()
        defer { lock.unlock() }
        purgeExpiredLocked()
        return entries.map(\.link)
    }

    /// Revokes one link by its public id (case-insensitive). Returns false if there is no such active link.
    @discardableResult
    public func revoke(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        purgeExpiredLocked()
        guard let index = entries.firstIndex(where: { $0.link.id.caseInsensitiveCompare(id) == .orderedSame }) else { return false }
        entries.remove(at: index)
        persistOrLogLocked()
        return true
    }

    /// Revokes every link. Returns how many active links were revoked.
    @discardableResult
    public func revokeAll() -> Int {
        lock.lock()
        defer { lock.unlock() }
        purgeExpiredLocked()
        let count = entries.count
        guard count > 0 else { return 0 }
        entries.removeAll()
        persistOrLogLocked()
        return count
    }

    // MARK: Tokens and ids

    private static func randomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw LinkStoreError.randomFailure(status) }
        return bytes
    }

    /// 128 random bits as 22 base64url characters (no padding).
    static func makeToken() throws -> String {
        Data(try randomBytes(16)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func isWellFormed(token: String) -> Bool {
        guard token.utf8.count == 22 else { return false }
        return token.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F
        }
    }

    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    /// 40 random bits as 8 base32 (RFC 4648 alphabet) characters.
    static func makeID() throws -> String {
        let bytes = try randomBytes(5)
        var buffer: UInt64 = 0
        for byte in bytes { buffer = buffer << 8 | UInt64(byte) }
        var result = ""
        for shift in stride(from: 35, through: 0, by: -5) {
            result.append(base32Alphabet[Int((buffer >> UInt64(shift)) & 0x1F)])
        }
        return result
    }

    static func hash(of token: String) -> [UInt8] {
        Array(SHA256.hash(data: Data(token.utf8)))
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    /// Trims, drops control characters, caps the length; empty becomes nil.
    static func sanitize(label: String?) -> String? {
        guard let label else { return nil }
        let cleaned = String(String.UnicodeScalarView(label.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(maximumLabelLength))
    }

    // MARK: Persistence (lock held)

    private static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private static func bytes(fromHex hex: String) -> [UInt8]? {
        guard hex.count == 64 else { return nil }
        var result: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            result.append(byte)
            index = next
        }
        return result
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func loadLocked() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch {
            log("link store: could not read \(fileURL.lastPathComponent) (\(error.localizedDescription)); starting empty")
            return
        }
        do {
            let contents = try Self.makeDecoder().decode(FileContents.self, from: data)
            guard contents.version == Self.fileFormatVersion else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "unsupported version \(contents.version)"))
            }
            var loaded: [Entry] = []
            for record in contents.links {
                guard let hash = Self.bytes(fromHex: record.tokenHash) else {
                    log("link store: dropped an entry with a malformed hash")
                    continue
                }
                let link = Link(id: record.id, mode: record.mode, label: record.label, ttl: record.ttl, createdAt: record.createdAt, expiresAt: record.expiresAt)
                loaded.append(Entry(link: link, hash: hash))
            }
            entries = loaded
            if let mode = SecureFile.mode(of: fileURL), mode != 0o600 { chmod(fileURL.path, 0o600) }
        } catch {
            let aside = fileURL.appendingPathExtension("corrupt")
            unlink(aside.path)
            let moved = rename(fileURL.path, aside.path) == 0
            log("link store: \(fileURL.lastPathComponent) is unreadable (\(error)); \(moved ? "moved aside as \(aside.lastPathComponent) and " : "")starting empty")
        }
    }

    private func persistLocked() throws {
        let records = entries.map { entry in
            Record(
                id: entry.link.id, tokenHash: Self.hex(entry.hash), mode: entry.link.mode, label: entry.link.label,
                ttl: entry.link.ttl, createdAt: entry.link.createdAt, expiresAt: entry.link.expiresAt
            )
        }
        let data = try Self.makeEncoder().encode(FileContents(version: Self.fileFormatVersion, links: records))
        try SecureFile.writePrivately(data, to: fileURL)
    }

    private func persistOrLogLocked() {
        do { try persistLocked() } catch {
            log("link store: \(LinkStoreError.persistenceFailed("\(error)"))")
        }
    }

    private func purgeExpiredLocked() {
        let current = now()
        let before = entries.count
        entries.removeAll { $0.link.isExpired(at: current) }
        if entries.count != before { persistOrLogLocked() }
    }
}
