import Foundation
import KumandaCore
import Testing
@testable import KumandaSystem

@Suite struct TailscaleLocatorTests {
    private func bridge(env: [String: String] = [:], existing: Set<String>) -> TailscaleBridge {
        TailscaleBridge(runner: FakeTailscale(), environment: env, isExecutable: { existing.contains($0) })
    }

    @Test func overrideWins() throws {
        let b = bridge(env: ["KUMANDA_TAILSCALE": "/custom/tailscale"], existing: ["/custom/tailscale", "/opt/homebrew/bin/tailscale"])
        #expect(try b.executablePath() == "/custom/tailscale")
    }

    @Test func wrongOverrideIsAnErrorNotASilentFallback() {
        let b = bridge(env: ["KUMANDA_TAILSCALE": "/custom/missing"], existing: ["/opt/homebrew/bin/tailscale"])
        #expect(throws: TailscaleError.notInstalled) { try b.executablePath() }
    }

    @Test func emptyOverrideIsIgnored() throws {
        let b = bridge(env: ["KUMANDA_TAILSCALE": ""], existing: ["/usr/local/bin/tailscale"])
        #expect(try b.executablePath() == "/usr/local/bin/tailscale")
    }

    @Test func candidateOrder() throws {
        let all: Set = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        #expect(try bridge(existing: all).executablePath() == "/opt/homebrew/bin/tailscale")
        #expect(try bridge(existing: all.subtracting(["/opt/homebrew/bin/tailscale"])).executablePath() == "/usr/local/bin/tailscale")
        #expect(try bridge(existing: ["/Applications/Tailscale.app/Contents/MacOS/Tailscale"]).executablePath() == "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
        #expect(throws: TailscaleError.notInstalled) { try bridge(existing: []).executablePath() }
    }
}

@Suite struct TailscaleBridgeTests {
    private let noVNC = [6443: "http://127.0.0.1:6080"]

    @Test func queriesParseTheCLIOutput() throws {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"])
        let bridge = fake.bridge()
        let status = try bridge.status()
        #expect(status.dnsName == FakeTailscale.host && status.selfLogin == "user@example.com" && status.isRunning)
        #expect(try bridge.serveStatus().state(forPort: 7443, internalPort: 47800) == .ours)
        #expect(fake.calls == [["status", "--json"], ["serve", "status", "--json"]])
        #expect(fake.mutations.isEmpty)
    }

    @Test func nonZeroExitBecomesCommandFailed() {
        final class Failing: ProcessRunning {
            func run(_ executable: String, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
                ProcessOutput(exitCode: 1, stderr: "failed to connect to local Tailscale service")
            }
        }
        let bridge = TailscaleBridge(runner: Failing(), environment: ["KUMANDA_TAILSCALE": "/fake"], isExecutable: { _ in true })
        #expect(throws: TailscaleError.commandFailed(command: "tailscale status --json", output: "failed to connect to local Tailscale service")) {
            try bridge.status()
        }
    }

    // MARK: enableServe

    @Test func enableServeAddsOurEntryWithTheExactCommand() throws {
        let fake = FakeTailscale(serve: noVNC)
        #expect(try fake.bridge().enableServe(port: 7443, internalPort: 47800) == .changed)
        #expect(fake.mutations == [["serve", "--bg", "--https=7443", "http://127.0.0.1:47800"]])
        #expect(fake.serve == [6443: "http://127.0.0.1:6080", 7443: "http://127.0.0.1:47800"]) // 6443 untouched
    }

    @Test func enableServeIsIdempotent() throws {
        let fake = FakeTailscale(serve: noVNC)
        let bridge = fake.bridge()
        #expect(try bridge.enableServe(port: 7443, internalPort: 47800) == .changed)
        #expect(try bridge.enableServe(port: 7443, internalPort: 47800) == .unchanged)
        #expect(try bridge.enableServe(port: 7443, internalPort: 47800) == .unchanged)
        #expect(fake.mutations.count == 1)
    }

    @Test func enableServeRefusesAPortThatProxiesElsewhere() {
        let fake = FakeTailscale(serve: noVNC)
        #expect(throws: TailscaleError.portInUse(port: 6443, target: "http://127.0.0.1:6080")) {
            try fake.bridge().enableServe(port: 6443, internalPort: 47800)
        }
        #expect(fake.mutations.isEmpty)
        #expect(fake.serve == noVNC)
    }

    @Test func enableServeRefusesWhenOurPortHasADifferentInternalPort() {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:47801"])
        #expect(throws: TailscaleError.portInUse(port: 7443, target: "http://127.0.0.1:47801")) {
            try fake.bridge().enableServe(port: 7443, internalPort: 47800)
        }
        #expect(fake.mutations.isEmpty)
    }

    @Test func enableServeRefusesFunnel() {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"])
        fake.funnel = [7443]
        #expect(throws: TailscaleError.funnelEnabled(port: 7443)) { try fake.bridge().enableServe(port: 7443, internalPort: 47800) }
        #expect(fake.mutations.isEmpty)
    }

    @Test func enableServeNeedsRunningTailscaleAndHTTPS() {
        let stopped = FakeTailscale(statusJSON: FakeTailscale.statusJSON(state: "Stopped"))
        #expect(throws: TailscaleError.notRunning(state: "Stopped")) { try stopped.bridge().enableServe(port: 7443, internalPort: 47800) }
        #expect(stopped.mutations.isEmpty)
        let noHTTPS = FakeTailscale(statusJSON: FakeTailscale.statusJSON(httpsEnabled: false))
        #expect(throws: TailscaleError.httpsNotEnabled) { try noHTTPS.bridge().enableServe(port: 7443, internalPort: 47800) }
        #expect(noHTTPS.mutations.isEmpty)
    }

    @Test func enableServeReportsCommandFailureAndVerifiesTheResult() {
        let failing = FakeTailscale()
        failing.failServeChange = "Serve is not enabled on your tailnet."
        #expect(throws: TailscaleError.commandFailed(
            command: "tailscale serve --bg --https=7443 http://127.0.0.1:47800", output: "Serve is not enabled on your tailnet."
        )) { try failing.bridge().enableServe(port: 7443, internalPort: 47800) }

        let silent = FakeTailscale()
        silent.ignoreServeChange = true
        #expect(throws: TailscaleError.verificationFailed(port: 7443)) { try silent.bridge().enableServe(port: 7443, internalPort: 47800) }
    }

    // MARK: disableServe

    @Test func disableServeRemovesOnlyOurEntry() throws {
        let fake = FakeTailscale(serve: noVNC.merging([7443: "http://127.0.0.1:47800"]) { $1 })
        #expect(try fake.bridge().disableServe(port: 7443, internalPort: 47800) == .changed)
        #expect(fake.mutations == [["serve", "--https=7443", "off"]])
        #expect(fake.serve == noVNC)
    }

    @Test func disableServeRefusesForeignEntries() {
        let fake = FakeTailscale(serve: noVNC)
        #expect(throws: TailscaleError.notOurs(port: 6443, target: "http://127.0.0.1:6080")) {
            try fake.bridge().disableServe(port: 6443, internalPort: 47800)
        }
        #expect(fake.mutations.isEmpty)
        #expect(fake.serve == noVNC)
    }

    @Test func disableServeOnAnEmptyPortDoesNothing() throws {
        let fake = FakeTailscale(serve: noVNC)
        #expect(try fake.bridge().disableServe(port: 7443, internalPort: 47800) == .unchanged)
        #expect(fake.mutations.isEmpty)
    }

    @Test func disableServeWithAnotherInternalPortLeavesItAlone() {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"])
        #expect(throws: TailscaleError.self) { try fake.bridge().disableServe(port: 7443, internalPort: 49999) }
        #expect(fake.mutations.isEmpty)
    }

    // MARK: inspect

    @Test func inspectReady() {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"])
        let inspection = fake.bridge().inspect(servePort: 7443, internalPort: 47800)
        #expect(inspection.problem == nil)
        #expect(inspection.readyHost == FakeTailscale.host)
        #expect(inspection.cliPath == "/fake/tailscale")
        #expect(inspection.serve == .ours)
    }

    @Test func inspectProblems() {
        #expect(missingTailscaleBridge().inspect(servePort: 7443, internalPort: 47800).problem == .notInstalled)
        let notServed = FakeTailscale(serve: [6443: "http://127.0.0.1:6080"]).bridge().inspect(servePort: 7443, internalPort: 47800)
        #expect(notServed.problem == .serveNotConfigured && notServed.readyHost == nil)
        let taken = FakeTailscale(serve: [7443: "http://127.0.0.1:1"]).bridge().inspect(servePort: 7443, internalPort: 47800)
        #expect(taken.problem == .portInUse(target: "http://127.0.0.1:1"))
        let funnel = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"])
        funnel.funnel = [7443]
        #expect(funnel.bridge().inspect(servePort: 7443, internalPort: 47800).problem == .funnelEnabled)
        let stopped = FakeTailscale(statusJSON: FakeTailscale.statusJSON(state: "NeedsLogin")).bridge().inspect(servePort: 7443, internalPort: 47800)
        #expect(stopped.problem == .notRunning(state: "NeedsLogin"))
        let noHTTPS = FakeTailscale(statusJSON: FakeTailscale.statusJSON(httpsEnabled: false)).bridge().inspect(servePort: 7443, internalPort: 47800)
        #expect(noHTTPS.problem == .httpsNotEnabled)
    }

    @Test func inspectNeverThrows() {
        let timing = FakeTailscale()
        timing.failStatusWith = TailscaleError.timedOut("tailscale status --json")
        let inspection = timing.bridge().inspect(servePort: 7443, internalPort: 47800)
        guard case .failed(let message)? = inspection.problem else { Issue.record("expected .failed"); return }
        #expect(message.contains("did not finish"))
        #expect(inspection.readyHost == nil)
    }
}

@Suite struct SystemProcessRunnerTests {
    @Test func capturesOutputAndExitCode() throws {
        let runner = SystemProcessRunner()
        let ok = try runner.run("/bin/echo", arguments: ["hello"], timeout: 5)
        #expect(ok.exitCode == 0 && String(decoding: ok.stdout, as: UTF8.self) == "hello\n")
        let failed = try runner.run("/usr/bin/false", arguments: [], timeout: 5)
        #expect(failed.exitCode == 1)
        let stderr = try runner.run("/bin/sh", arguments: ["-c", "echo oops >&2; exit 3"], timeout: 5)
        #expect(stderr.exitCode == 3 && stderr.stderr == "oops\n")
    }

    @Test func largeOutputDoesNotDeadlock() throws {
        let result = try SystemProcessRunner().run("/bin/sh", arguments: ["-c", "head -c 500000 /dev/zero | tr '\\0' 'x'"], timeout: 10)
        #expect(result.stdout.count == 500_000)
    }

    @Test func timeoutKillsTheProcess() {
        let started = Date()
        #expect(throws: TailscaleError.timedOut("sleep 30")) {
            try SystemProcessRunner().run("/bin/sleep", arguments: ["30"], timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func missingExecutableIsALaunchFailure() {
        #expect(throws: TailscaleError.self) { try SystemProcessRunner().run("/nonexistent/tool", arguments: [], timeout: 1) }
    }
}
