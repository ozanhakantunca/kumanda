import Foundation

public struct ProcessOutput: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: String

    public init(exitCode: Int32, stdout: Data = Data(), stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs an executable and waits for it. Injectable so the Tailscale bridge can be tested without Tailscale.
public protocol ProcessRunning: Sendable {
    /// Throws `TailscaleError.timedOut` after `timeout` seconds (the process is killed) and
    /// `TailscaleError.launchFailed` when it cannot be started.
    func run(_ executable: String, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput
}

/// Real `Process`-based runner. Blocking: call it off the main thread for anything that can be slow.
public struct SystemProcessRunner: ProcessRunning {
    public init() {}

    private final class Collected: @unchecked Sendable {
        var data = Data()
    }

    public func run(_ executable: String, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch {
            throw TailscaleError.launchFailed("\(executable): \(error.localizedDescription)")
        }

        let out = Collected()
        let err = Collected()
        let readers = DispatchGroup()
        // Dedicated threads, not the global queue: when the GCD pool is busy (many blocking callers, a
        // small CI machine) a queued reader could start late, the child would block on a full pipe and
        // never exit, and the run would time out. A thread starts reading right away.
        for (pipe, sink) in [(outPipe, out), (errPipe, err)] {
            readers.enter()
            let reader = Thread {
                sink.data = pipe.fileHandleForReading.readDataToEndOfFile()
                readers.leave()
            }
            reader.name = "kumanda.process-reader"
            reader.start()
        }

        let command = ([URL(fileURLWithPath: executable).lastPathComponent] + arguments).joined(separator: " ")
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            _ = readers.wait(timeout: .now() + 2)
            throw TailscaleError.timedOut(command)
        }
        // Bounded: a grandchild that inherited the pipe can keep it open after the child exits.
        if readers.wait(timeout: .now() + max(timeout, 2)) == .timedOut {
            throw TailscaleError.timedOut(command)
        }
        return ProcessOutput(exitCode: process.terminationStatus, stdout: out.data, stderr: String(decoding: err.data, as: UTF8.self))
    }
}
