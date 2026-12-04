import Foundation
import KumandaCore

public enum TailscaleError: Error, Equatable, CustomStringConvertible {
    case notInstalled
    case launchFailed(String)
    case timedOut(String)
    case commandFailed(command: String, output: String)
    case invalidOutput(String)
    case notRunning(state: String)
    case httpsNotEnabled
    case portInUse(port: Int, target: String)
    case funnelEnabled(port: Int)
    case notOurs(port: Int, target: String)
    case verificationFailed(port: Int)

    public var description: String {
        switch self {
        case .notInstalled:
            "The Tailscale command line tool was not found. Install Tailscale (or set KUMANDA_TAILSCALE to its path)."
        case .launchFailed(let reason): "Could not run Tailscale: \(reason)"
        case .timedOut(let command): "'\(command)' did not finish in time."
        case .commandFailed(let command, let output): "'\(command)' failed: \(output)"
        case .invalidOutput(let what): what
        case .notRunning(let state): "Tailscale is not running or not signed in (state: \(state))."
        case .httpsNotEnabled:
            "HTTPS certificates are not enabled for this tailnet. Enable HTTPS in the Tailscale admin console (DNS page), then try again."
        case .portInUse(let port, let target):
            "Port \(port) is already used by another Tailscale serve entry (\(target)). Kumanda does not change other entries."
        case .funnelEnabled(let port):
            "Tailscale Funnel is enabled for port \(port); that would expose Kumanda to the public internet. Turn it off with: tailscale funnel --https=\(port) off"
        case .notOurs(let port, let target):
            "Port \(port) is not served by Kumanda (it points at \(target)); leaving it alone."
        case .verificationFailed(let port):
            "Tailscale accepted the command but port \(port) does not show up in 'tailscale serve status'."
        }
    }
}

/// What is wrong with the Tailscale side, if anything. Produced by `TailscaleBridge.inspect`.
public enum TailscaleProblem: Equatable, Sendable {
    case notInstalled
    case notRunning(state: String)
    case httpsNotEnabled
    case serveNotConfigured
    case portInUse(target: String)
    case funnelEnabled
    case failed(String)
}

/// A non-throwing snapshot of the Tailscale side, for status displays and link creation.
public struct TailscaleInspection: Equatable, Sendable {
    public var cliPath: String?
    public var status: TailscaleStatus?
    public var serve: ServeState?
    public var problem: TailscaleProblem?

    /// The MagicDNS host name when everything is ready for links, else nil.
    public var readyHost: String? { problem == nil ? status?.dnsName : nil }
}

public enum ServeChange: Equatable, Sendable {
    /// Nothing had to be done.
    case unchanged
    /// The serve entry was added or removed.
    case changed
}

/// Wraps the `tailscale` CLI. Blocking calls; run them off the main thread when latency matters.
public struct TailscaleBridge: Sendable {
    public static let defaultCandidates = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    private let runner: ProcessRunning
    private let environment: [String: String]
    private let candidates: [String]
    private let isExecutable: @Sendable (String) -> Bool
    /// Timeout for the read-only commands.
    public var queryTimeout: TimeInterval
    /// Timeout for `serve` changes (the first HTTPS setup can take a while).
    public var changeTimeout: TimeInterval

    public init(
        runner: ProcessRunning = SystemProcessRunner(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        candidates: [String] = TailscaleBridge.defaultCandidates,
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        queryTimeout: TimeInterval = 5,
        changeTimeout: TimeInterval = 30
    ) {
        self.runner = runner
        self.environment = environment
        self.candidates = candidates
        self.isExecutable = isExecutable
        self.queryTimeout = queryTimeout
        self.changeTimeout = changeTimeout
    }

    // MARK: Locating the CLI

    /// `KUMANDA_TAILSCALE` first (when set it is the only candidate, so a wrong override is an error, not
    /// a silent fallback), then the standard install locations.
    public func executablePath() throws -> String {
        if let override = environment["KUMANDA_TAILSCALE"], !override.isEmpty {
            guard isExecutable(override) else { throw TailscaleError.notInstalled }
            return override
        }
        guard let path = candidates.first(where: isExecutable) else { throw TailscaleError.notInstalled }
        return path
    }

    // MARK: Queries

    public func status() throws -> TailscaleStatus {
        let output = try run(["status", "--json"], timeout: queryTimeout)
        do { return try TailscaleStatus.parse(output.stdout) } catch {
            throw TailscaleError.invalidOutput("\(error)")
        }
    }

    public func serveStatus() throws -> ServeConfig {
        let output = try run(["serve", "status", "--json"], timeout: queryTimeout)
        do { return try ServeConfig.parse(output.stdout) } catch {
            throw TailscaleError.invalidOutput("\(error)")
        }
    }

    /// Never throws: every failure becomes `problem`.
    public func inspect(servePort: Int, internalPort: Int) -> TailscaleInspection {
        var result = TailscaleInspection()
        do { result.cliPath = try executablePath() } catch {
            result.problem = .notInstalled
            return result
        }
        do {
            let status = try status()
            result.status = status
            guard status.isRunning, status.dnsName != nil else {
                result.problem = .notRunning(state: status.isRunning ? "no host name" : status.backendState)
                return result
            }
            let state = try serveStatus().state(forPort: servePort, internalPort: internalPort)
            result.serve = state
            switch state {
            case .ours: break
            case .notServed: result.problem = status.canServeHTTPS ? .serveNotConfigured : .httpsNotEnabled
            case .foreign(let description): result.problem = .portInUse(target: description)
            case .funnelEnabled: result.problem = .funnelEnabled
            }
        } catch let error as TailscaleError {
            if case .commandFailed = error, result.status == nil {
                result.problem = .notRunning(state: "unreachable")
            } else {
                result.problem = .failed(error.description)
            }
        } catch {
            result.problem = .failed("\(error)")
        }
        return result
    }

    // MARK: Changes

    /// `tailscale serve --bg --https=<port> http://127.0.0.1:<internalPort>`.
    /// Idempotent: already pointing at us does nothing. Refuses when the port belongs to something else.
    @discardableResult
    public func enableServe(port: Int, internalPort: Int) throws -> ServeChange {
        let status = try status()
        guard status.isRunning else { throw TailscaleError.notRunning(state: status.backendState) }
        switch try serveStatus().state(forPort: port, internalPort: internalPort) {
        case .ours: return .unchanged
        case .foreign(let description): throw TailscaleError.portInUse(port: port, target: description)
        case .funnelEnabled: throw TailscaleError.funnelEnabled(port: port)
        case .notServed: break
        }
        guard status.canServeHTTPS else { throw TailscaleError.httpsNotEnabled }
        _ = try run(["serve", "--bg", "--https=\(port)", "http://127.0.0.1:\(internalPort)"], timeout: changeTimeout)
        guard try serveStatus().state(forPort: port, internalPort: internalPort) == .ours else {
            throw TailscaleError.verificationFailed(port: port)
        }
        return .changed
    }

    /// `tailscale serve --https=<port> off`, only when `port` currently proxies to `127.0.0.1:<internalPort>`.
    /// Any other port or entry is never touched. A port that serves nothing is a no-op.
    @discardableResult
    public func disableServe(port: Int, internalPort: Int) throws -> ServeChange {
        switch try serveStatus().state(forPort: port, internalPort: internalPort) {
        case .notServed: return .unchanged
        case .foreign(let description): throw TailscaleError.notOurs(port: port, target: description)
        case .ours, .funnelEnabled: break
        }
        _ = try run(["serve", "--https=\(port)", "off"], timeout: changeTimeout)
        return .changed
    }

    // MARK: Running

    private func run(_ arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        let path = try executablePath()
        let output = try runner.run(path, arguments: arguments, timeout: timeout)
        guard output.exitCode == 0 else {
            let text = (output.stderr.isEmpty ? String(decoding: output.stdout, as: UTF8.self) : output.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw TailscaleError.commandFailed(
                command: (["tailscale"] + arguments).joined(separator: " "),
                output: String(text.prefix(500))
            )
        }
        return output
    }
}
