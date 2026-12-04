import Foundation
import KumandaCore
import KumandaSystem
@testable import Kumanda

/// A temp directory (mode 0700, so it is a valid control socket directory) that deletes itself.
final class TempDir: @unchecked Sendable {
    let url: URL
    var path: String { url.path }
    init() throws {
        var template = Array((NSTemporaryDirectory() + "kumanda.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw CocoaError(.fileWriteUnknown) }
        url = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        chmod(url.path, 0o700)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
}

final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    func add(_ message: String) { lock.lock(); messages.append(message); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return messages }
}

final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    var text: String { all.joined(separator: "\n") }
}

/// Runs blocking socket I/O on a GCD thread, so it never occupies the Swift concurrency pool or the main actor.
func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(with: Result { try body() }) }
    }
}

/// A stand-in for the `tailscale` CLI with a small stateful serve config. Everything is anonymized.
final class FakeTailscale: ProcessRunning, @unchecked Sendable {
    static let host = "example-mac.tail0000.ts.net"

    static func statusJSON(state: String = "Running", httpsEnabled: Bool = true) -> String {
        """
        {"Version":"1.0.0-test","BackendState":"\(state)",
         "Self":{"DNSName":"\(host).","UserID":1001,"HostName":"example-mac"},
         "MagicDNSSuffix":"tail0000.ts.net",
         "CertDomains":\(httpsEnabled ? "[\"\(host)\"]" : "null"),
         "User":{"1001":{"ID":1001,"LoginName":"user@example.com"}}}
        """
    }

    private let lock = NSLock()
    private var _statusJSON: String
    private var _serve: [Int: String]
    private var _funnel: Set<Int> = []
    private var _calls: [[String]] = []
    /// When set, `serve --bg …` fails with this stderr.
    var failServeChange: String?
    /// When true, `serve --bg …` succeeds but changes nothing (to test post-change verification).
    var ignoreServeChange = false
    var failStatusWith: Error?

    init(statusJSON: String = FakeTailscale.statusJSON(), serve: [Int: String] = [:]) {
        _statusJSON = statusJSON
        _serve = serve
    }

    var statusJSON: String {
        get { lock.lock(); defer { lock.unlock() }; return _statusJSON }
        set { lock.lock(); _statusJSON = newValue; lock.unlock() }
    }
    var serve: [Int: String] {
        get { lock.lock(); defer { lock.unlock() }; return _serve }
        set { lock.lock(); _serve = newValue; lock.unlock() }
    }
    var funnel: Set<Int> {
        get { lock.lock(); defer { lock.unlock() }; return _funnel }
        set { lock.lock(); _funnel = newValue; lock.unlock() }
    }
    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return _calls }
    /// Calls that would change serve configuration.
    var mutations: [[String]] { calls.filter { $0.first == "serve" && $0.dropFirst().first != "status" } }

    private func renderServe() -> String {
        guard !_serve.isEmpty else { return "{}" }
        let tcp = _serve.keys.sorted().map { "\"\($0)\":{\"HTTPS\":true}" }.joined(separator: ",")
        let web = _serve.sorted { $0.key < $1.key }.map {
            "\"\(Self.host):\($0.key)\":{\"Handlers\":{\"/\":{\"Proxy\":\"\($0.value)\"}}}"
        }.joined(separator: ",")
        let funnel = _funnel.isEmpty ? "" : ",\"AllowFunnel\":{" + _funnel.sorted().map { "\"\(Self.host):\($0)\":true" }.joined(separator: ",") + "}"
        return "{\"TCP\":{\(tcp)},\"Web\":{\(web)}\(funnel)}"
    }

    func run(_ executable: String, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        lock.lock()
        defer { lock.unlock() }
        _calls.append(arguments)
        switch arguments {
        case ["status", "--json"]:
            if let failStatusWith { throw failStatusWith }
            return ProcessOutput(exitCode: 0, stdout: Data(_statusJSON.utf8))
        case ["serve", "status", "--json"]:
            return ProcessOutput(exitCode: 0, stdout: Data(renderServe().utf8))
        case _ where arguments.count == 4 && arguments[0] == "serve" && arguments[1] == "--bg" && arguments[2].hasPrefix("--https="):
            if let failServeChange { return ProcessOutput(exitCode: 1, stderr: failServeChange) }
            if !ignoreServeChange, let port = Int(arguments[2].dropFirst("--https=".count)) { _serve[port] = arguments[3] }
            return ProcessOutput(exitCode: 0, stdout: Data("Available within your tailnet\n".utf8))
        case _ where arguments.count == 3 && arguments[0] == "serve" && arguments[1].hasPrefix("--https=") && arguments[2] == "off":
            if let port = Int(arguments[1].dropFirst("--https=".count)) { _serve[port] = nil; _funnel.remove(port) }
            return ProcessOutput(exitCode: 0)
        default:
            return ProcessOutput(exitCode: 1, stderr: "unexpected arguments \(arguments)")
        }
    }

    func bridge() -> TailscaleBridge {
        TailscaleBridge(
            runner: self, environment: ["KUMANDA_TAILSCALE": "/fake/tailscale"], isExecutable: { $0 == "/fake/tailscale" },
            queryTimeout: 1, changeTimeout: 1
        )
    }
}

/// A bridge whose CLI cannot be found.
func missingTailscaleBridge() -> TailscaleBridge {
    TailscaleBridge(runner: FakeTailscale(), environment: [:], candidates: ["/nope/tailscale"], isExecutable: { _ in false })
}

/// Everything a ControlPlane test needs, with real files in a temp dir and a socket nobody else uses.
@MainActor
struct ControlRig {
    let dir: TempDir
    let tailscale: FakeTailscale
    let store: LinkStore
    let log = LogBox()
    let clock = RigClock()
    let granted: PermissionBox
    let plane: ControlPlane
    let socketPath: String

    init(
        tailscale: FakeTailscale = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"]),
        bridge: TailscaleBridge? = nil,
        granted: Set<Permission> = Set(Permission.allCases),
        config: String? = nil
    ) throws {
        let dir = try TempDir()
        self.dir = dir
        self.tailscale = tailscale
        let clock = self.clock
        let log = self.log
        store = LinkStore(fileURL: dir.file("data/links.json"), now: { clock.now() })
        self.granted = PermissionBox(granted)
        socketPath = try CLISocket.path(inDirectory: dir.path)
        let configURL = dir.file("config/config.json")
        if let config {
            try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(config.utf8).write(to: configURL)
        }
        let box = self.granted
        let path = socketPath
        plane = ControlPlane(dependencies: ControlPlane.Dependencies(
            store: store, settingsURL: configURL, bridge: bridge ?? tailscale.bridge(),
            isPermissionGranted: { box.isGranted($0) },
            socketPath: { path }, verifyPeer: { _ in true }, now: { clock.now() },
            version: "9.9.9", log: { log.add($0) }
        ))
    }

    var configURL: URL { dir.file("config/config.json") }

    func client(autoStart: Bool = false) -> CLIClient {
        let path = socketPath
        return CLIClient(socketPath: { path }, verifyPeer: { _ in true }, autoStart: autoStart, startupTimeout: 1, pollInterval: 0.05)
    }

    /// Runs a CLI command the way the executable does, on a background thread (the app answers on the main actor).
    func run(_ command: CLICommand, client: CLIClient? = nil) async throws -> (code: Int32, out: String, err: String) {
        let client = client ?? self.client()
        let out = Lines()
        let err = Lines()
        let code = try await blocking {
            CLIEntry.execute(command, client: client, console: CLIConsole(out: { out.add($0) }, err: { err.add($0) }))
        }
        return (code, out.text, err.text)
    }
}

final class RigClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

final class PermissionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var set: Set<Permission>
    init(_ set: Set<Permission>) { self.set = set }
    func isGranted(_ permission: Permission) -> Bool { lock.lock(); defer { lock.unlock() }; return set.contains(permission) }
    func revoke(_ permission: Permission) { lock.lock(); set.remove(permission); lock.unlock() }
    func grant(_ permission: Permission) { lock.lock(); set.insert(permission); lock.unlock() }
}
