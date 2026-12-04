import Foundation
import KumandaCore

/// Why a request never produced a response.
enum CLIClientError: Error, Equatable {
    /// Exit 2: the app is not running and could not be started.
    case notStarted(String)
    /// Exit 1: the app was reached (or its socket was unusable) but the exchange failed.
    case transport(String)

    var message: String {
        switch self {
        case .notStarted(let message), .transport(let message): message
        }
    }

    var exitCode: Int32 {
        switch self {
        case .notStarted: 2
        case .transport: 1
        }
    }
}

enum CLILaunchOutcome: Equatable {
    case launched
    case notInstalled
    case failed(String)
}

/// The CLI side of the control socket: sends one request, starting the app first when nobody answers.
struct CLIClient {
    static let bundleIdentifier = "io.github.ozanhakantunca.kumanda"

    var socketPath: () throws -> String = { try CLISocket.defaultPath() }
    var verifyPeer: CLIPeerVerifier = CLIPeerVerification.verify
    /// False when `KUMANDA_SOCKET` points elsewhere: the installed app would not listen there.
    var autoStart = true
    var launch: () -> CLILaunchOutcome = CLIClient.launchWithLaunchServices
    var startupTimeout: TimeInterval = 10
    var pollInterval: TimeInterval = 0.2

    func send(_ request: ControlRequest, responseTimeout: TimeInterval = 30) -> Result<ControlResponse, CLIClientError> {
        let path: String
        let payload: Data
        do {
            path = try socketPath()
            payload = try ControlProtocol.encode(request)
        } catch let error as CLITransportError {
            return .failure(.transport(error.message))
        } catch {
            return .failure(.transport("Invalid control request: \(error)"))
        }

        func attempt() -> Result<ControlResponse, CLITransportError> {
            do {
                let data = try CLISocket.exchange(payload, path: path, verifyPeer: verifyPeer, responseTimeout: responseTimeout)
                guard let response = try? ControlProtocol.decode(ControlResponse.self, from: data) else {
                    return .success(.failure(.failure, "The running Kumanda sent an unreadable answer. A different Kumanda build may be running; quit it and try again."))
                }
                return .success(response)
            } catch let error as CLITransportError {
                return .failure(error)
            } catch {
                return .failure(.closed)
            }
        }

        switch attempt() {
        case .success(let response): return .success(response)
        case .failure(let error) where error != .notRunning: return .failure(.transport(error.message))
        case .failure: break
        }
        guard autoStart else { return .failure(.notStarted(CLITransportError.notRunning.message)) }

        switch launch() {
        case .launched: break
        case .notInstalled:
            return .failure(.notStarted("Kumanda is not installed (LaunchServices cannot find \(Self.bundleIdentifier)). Install Kumanda.app, then run this command again."))
        case .failed(let reason):
            return .failure(.notStarted("Could not start Kumanda: \(reason). Open Kumanda.app yourself and run this command again."))
        }

        let deadline = Date().addingTimeInterval(startupTimeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: pollInterval)
            switch attempt() {
            case .success(let response): return .success(response)
            case .failure(let error) where error != .notRunning: return .failure(.transport(error.message))
            case .failure: continue
            }
        }
        return .failure(.notStarted("Kumanda was started but its control socket did not answer within \(Int(startupTimeout)) seconds. Open Kumanda.app and check its menu bar icon, then run this command again."))
    }

    /// `open -g -b <bundle id>`: starts the app in the background; fails if LaunchServices does not know it.
    static func launchWithLaunchServices() -> CLILaunchOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-b", bundleIdentifier]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return .failed(error.localizedDescription) }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? .launched : .notInstalled
    }
}
