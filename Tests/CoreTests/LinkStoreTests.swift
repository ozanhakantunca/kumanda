import Foundation
import Testing
@testable import KumandaCore

/// A temp directory that deletes itself.
final class TempDir: @unchecked Sendable {
    let url: URL
    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("kumanda-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
}

/// A clock the test can move.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

private func makeStore(_ dir: TempDir, clock: TestClock = TestClock(), name: String = "state/links.json") -> LinkStore {
    LinkStore(fileURL: dir.file(name), now: { clock.now() })
}

@Suite struct LinkStoreTests {
    @Test func createReturnsLinkAndTokenOnce() throws {
        let dir = try TempDir()
        let clock = TestClock()
        let store = makeStore(dir, clock: clock)
        let issued = try store.create(ttl: .oneHour, mode: .control, label: "  Phone\n ")
        #expect(issued.token.count == 22)
        #expect(!issued.token.contains("=") && !issued.token.contains("+") && !issued.token.contains("/"))
        #expect(issued.link.id.count == 8)
        #expect(issued.link.id.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".contains($0) })
        #expect(issued.link.label == "Phone")
        #expect(issued.link.mode == .control)
        #expect(issued.link.expiresAt == clock.now().addingTimeInterval(3600))
        #expect(store.validate(token: issued.token) == issued.link)
        #expect(store.list() == [issued.link])
    }

    @Test func tokensAndIdsAreUnique() throws {
        let dir = try TempDir()
        let store = makeStore(dir)
        let issued = try (0..<50).map { _ in try store.create(ttl: .permanent, mode: .viewOnly) }
        #expect(Set(issued.map(\.token)).count == 50)
        #expect(Set(issued.map(\.link.id)).count == 50)
    }

    @Test func onlyTheHashIsStored() throws {
        let dir = try TempDir()
        let store = makeStore(dir)
        let issued = try store.create(ttl: .eightHours, mode: .control, label: "secret-label-check")
        let text = try String(contentsOf: dir.file("state/links.json"), encoding: .utf8)
        #expect(!text.contains(issued.token))
        #expect(text.contains(LinkStore.hash(of: issued.token).map { String(format: "%02x", $0) }.joined()))
        #expect(text.contains(issued.link.id))
        // Nothing in the file reveals the token even in pieces of useful length.
        #expect(!text.contains(String(issued.token.prefix(10))))
    }

    @Test func filePermissions() throws {
        let dir = try TempDir()
        let store = makeStore(dir)
        _ = try store.create(ttl: .oneHour, mode: .control)
        #expect(SecureFile.mode(of: dir.file("state/links.json")) == 0o600)
        #expect(SecureFile.mode(of: dir.file("state")) == 0o700)
        // No temporary files are left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.file("state").path)
        #expect(leftovers == ["links.json"])
    }

    @Test func looseDirectoryAndFileAreTightened() throws {
        let dir = try TempDir()
        let stateDir = dir.file("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let first = makeStore(dir)
        _ = try first.create(ttl: .oneHour, mode: .control)
        #expect(SecureFile.mode(of: stateDir) == 0o700)
        chmod(dir.file("state/links.json").path, 0o644)
        _ = makeStore(dir)
        #expect(SecureFile.mode(of: dir.file("state/links.json")) == 0o600)
    }

    @Test(arguments: [(LinkTTL.thirtyMinutes, 30.0 * 60), (.oneHour, 3600.0), (.eightHours, 8.0 * 3600)])
    func expiry(ttl: LinkTTL, seconds: TimeInterval) throws {
        let dir = try TempDir()
        let clock = TestClock()
        let store = makeStore(dir, clock: clock)
        let issued = try store.create(ttl: ttl, mode: .control)
        clock.advance(seconds - 1)
        #expect(store.validate(token: issued.token) != nil)
        clock.advance(1)
        #expect(store.validate(token: issued.token) == nil)
        #expect(store.list().isEmpty)
    }

    @Test func permanentNeverExpires() throws {
        let dir = try TempDir()
        let clock = TestClock()
        let store = makeStore(dir, clock: clock)
        let issued = try store.create(ttl: .permanent, mode: .viewOnly)
        #expect(issued.link.expiresAt == nil)
        clock.advance(10 * 365 * 24 * 3600)
        #expect(store.validate(token: issued.token) != nil)
    }

    @Test func expiredLinksArePurgedFromDisk() throws {
        let dir = try TempDir()
        let clock = TestClock()
        let store = makeStore(dir, clock: clock)
        let short = try store.create(ttl: .thirtyMinutes, mode: .control)
        let permanent = try store.create(ttl: .permanent, mode: .control)
        clock.advance(3600)
        #expect(store.list().map(\.id) == [permanent.link.id])
        let text = try String(contentsOf: dir.file("state/links.json"), encoding: .utf8)
        #expect(!text.contains(short.link.id))
        #expect(text.contains(permanent.link.id))
    }

    @Test func validateRejectsUnknownAndMalformedTokens() throws {
        let dir = try TempDir()
        let store = makeStore(dir)
        let issued = try store.create(ttl: .oneHour, mode: .control)
        #expect(store.validate(token: "") == nil)
        #expect(store.validate(token: "short") == nil)
        #expect(store.validate(token: String(repeating: "A", count: 22)) == nil)
        #expect(store.validate(token: issued.token + "A") == nil)
        #expect(store.validate(token: String(issued.token.dropLast()) + (issued.token.hasSuffix("A") ? "B" : "A")) == nil)
        #expect(store.validate(token: issued.link.id) == nil) // the public id is not a credential
    }

    @Test func revokeAndRevokeAll() throws {
        let dir = try TempDir()
        let store = makeStore(dir)
        let a = try store.create(ttl: .oneHour, mode: .control)
        let b = try store.create(ttl: .oneHour, mode: .viewOnly)
        let c = try store.create(ttl: .permanent, mode: .control)
        #expect(store.revoke(id: a.link.id.lowercased())) // ids are case-insensitive
        #expect(store.validate(token: a.token) == nil)
        #expect(!store.revoke(id: a.link.id))
        #expect(!store.revoke(id: "NOSUCHID"))
        #expect(store.validate(token: b.token) != nil)
        #expect(store.revokeAll() == 2)
        #expect(store.validate(token: b.token) == nil && store.validate(token: c.token) == nil)
        #expect(store.revokeAll() == 0)
        #expect(store.list().isEmpty)
    }

    @Test func persistenceAcrossInstances() throws {
        let dir = try TempDir()
        let clock = TestClock()
        let first = makeStore(dir, clock: clock)
        let a = try first.create(ttl: .eightHours, mode: .viewOnly, label: "tablet")
        let b = try first.create(ttl: .permanent, mode: .control)
        first.revoke(id: b.link.id)

        let second = makeStore(dir, clock: clock)
        #expect(second.validate(token: a.token)?.label == "tablet")
        #expect(second.validate(token: a.token)?.mode == .viewOnly)
        #expect(second.validate(token: b.token) == nil)
        #expect(second.list().count == 1)
    }

    @Test func labelSanitizing() {
        #expect(LinkStore.sanitize(label: nil) == nil)
        #expect(LinkStore.sanitize(label: "   \n ") == nil)
        #expect(LinkStore.sanitize(label: "a\u{0}b\tc") == "abc")
        #expect(LinkStore.sanitize(label: String(repeating: "x", count: 500))?.count == LinkStore.maximumLabelLength)
    }

    @Test func corruptFileIsQuarantinedAndStoreStartsEmpty() throws {
        let dir = try TempDir()
        let url = dir.file("state/links.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ this is not json".utf8).write(to: url)
        let messages = LogBox()
        let store = LinkStore(fileURL: url, log: { messages.add($0) })
        #expect(store.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path + ".corrupt"))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(messages.all.contains { $0.contains("unreadable") })
        // The store still works afterwards.
        let issued = try store.create(ttl: .oneHour, mode: .control)
        #expect(LinkStore(fileURL: url).validate(token: issued.token) != nil)
    }

    @Test func unsupportedVersionIsTreatedAsCorrupt() throws {
        let dir = try TempDir()
        let url = dir.file("state/links.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version": 99, "links": []}"#.utf8).write(to: url)
        let store = LinkStore(fileURL: url)
        #expect(store.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.path + ".corrupt"))
    }

    @Test func entryWithBadHashIsDroppedOthersKept() throws {
        let dir = try TempDir()
        let url = dir.file("state/links.json")
        let store = LinkStore(fileURL: url)
        let good = try store.create(ttl: .permanent, mode: .control)
        var text = try String(contentsOf: url, encoding: .utf8)
        // Add a record with a malformed hash by duplicating the array element structurally.
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        var links = object["links"] as! [[String: Any]]
        var bad = links[0]
        bad["id"] = "BADBADBA"
        bad["tokenHash"] = "zz"
        links.append(bad)
        var edited = object
        edited["links"] = links
        text = String(decoding: try JSONSerialization.data(withJSONObject: edited), as: UTF8.self)
        try Data(text.utf8).write(to: url)
        let reloaded = LinkStore(fileURL: url)
        #expect(reloaded.list().map(\.id) == [good.link.id])
    }

    @Test func concurrentUseIsSafe() async throws {
        let dir = try TempDir()
        let store = makeStore(dir)
        let issued = try (0..<10).map { _ in try store.create(ttl: .permanent, mode: .control) }
        await withTaskGroup(of: Bool.self) { group in
            for index in 0..<200 {
                group.addTask {
                    if index % 5 == 0 { _ = try? store.create(ttl: .oneHour, mode: .control) }
                    return store.validate(token: issued[index % issued.count].token) != nil
                }
            }
            for await ok in group { #expect(ok) }
        }
        #expect(store.list().count >= 10)
    }

    @Test func constantTimeCompare() {
        #expect(LinkStore.constantTimeEqual([1, 2, 3], [1, 2, 3]))
        #expect(!LinkStore.constantTimeEqual([1, 2, 3], [1, 2, 4]))
        #expect(!LinkStore.constantTimeEqual([1, 2], [1, 2, 3]))
    }
}

final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    func add(_ message: String) { lock.lock(); messages.append(message); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return messages }
}
