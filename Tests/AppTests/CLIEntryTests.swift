import Foundation
import KumandaCore
import Testing
@testable import Kumanda

@Suite struct CLIDispatchTests {
    private func dispatch(_ args: [String], ppid: pid_t = 4242) -> CLIEntry.Dispatch {
        CLIEntry.dispatch(arguments: ["/usr/local/bin/kumanda"] + args, parentProcessID: ppid)
    }

    @Test func launchedByLaunchServicesStartsTheApp() {
        #expect(dispatch([], ppid: 1) == .startApp)
        #expect(dispatch(["-psn_0_12345"], ppid: 1) == .startApp)
    }

    @Test func runAppAlwaysStartsTheApp() {
        #expect(dispatch(["--run-app"]) == .startApp)
        #expect(dispatch(["--run-app"], ppid: 1) == .startApp)
    }

    @Test func noArgumentsFromATerminalOrAgentPrintHelpAndNeverStartTheGUI() {
        #expect(dispatch([], ppid: 4242) == .command(.help))
        #expect(dispatch([], ppid: 0) == .command(.help))
    }

    @Test func anythingElseIsACommand() {
        #expect(dispatch(["link"]) == .command(.link(ttl: nil, mode: .control, label: nil, json: false)))
        #expect(dispatch(["link"], ppid: 1) == .command(.link(ttl: nil, mode: .control, label: nil, json: false)))
        #expect(dispatch(["--version"]) == .command(.version))
        #expect(dispatch(["--help"]) == .command(.help))
        if case .usageError = dispatch(["--run-app", "extra"]) {} else { Issue.record("expected a usage error") }
        if case .usageError = dispatch(["bogus"]) {} else { Issue.record("expected a usage error") }
    }

    @Test func runReturnsNilOnlyForTheApp() {
        let console = CLIConsole(out: { _ in }, err: { _ in })
        let client = CLIClient(autoStart: false)
        func run(_ args: [String], ppid: pid_t) -> Int32? {
            CLIEntry.run(arguments: ["kumanda"] + args, parentProcessID: ppid, client: client, console: console)
        }
        #expect(run([], ppid: 1) == nil)
        #expect(run(["--run-app"], ppid: 4242) == nil)
        #expect(run([], ppid: 4242) == 0) // help
    }

    @Test func usageErrorsExit64WithoutTouchingTheApp() {
        let out = Lines()
        let err = Lines()
        let console = CLIConsole(out: { out.add($0) }, err: { err.add($0) })
        // A client that would fail the test if it were used.
        let client = CLIClient(socketPath: { Issue.record("must not connect"); return "/nonexistent" }, autoStart: false)
        let code = CLIEntry.run(arguments: ["kumanda", "link", "--ttl", "2h"], parentProcessID: 4242, client: client, console: console)
        #expect(code == 64)
        #expect(out.all.isEmpty) // stdout carries only results
        for spelling in ["30m", "1h", "8h", "permanent"] { #expect(err.text.contains(spelling)) }
        #expect(err.text.hasPrefix("kumanda: "))
    }

    @Test func helpAndVersionNeedNoApp() {
        let out = Lines()
        let err = Lines()
        let console = CLIConsole(out: { out.add($0) }, err: { err.add($0) })
        let client = CLIClient(socketPath: { Issue.record("must not connect"); return "/nonexistent" }, autoStart: false)
        #expect(CLIEntry.execute(.help, client: client, console: console) == 0)
        #expect(out.text.contains("kumanda link"))
        #expect(CLIEntry.execute(.version, client: client, console: console) == 0)
        #expect(out.all.last?.hasPrefix("Kumanda ") == true)
        #expect(err.all.isEmpty)
    }
}

@Suite struct AppVersionTests {
    @Test func unbundledIsDev() throws {
        let dir = try TempDir() // a plain folder: no Info.plist, no executable
        #expect(AppVersion.current(bundle: try #require(Bundle(path: dir.path))) == "dev")
    }

    @Test func readsTheBundleVersion() throws {
        let dir = try TempDir()
        let contents = dir.file("Fake.app/Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": "1.2.3", "CFBundleExecutable": "Fake", "CFBundleIdentifier": "example.fake"]
        try (plist as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        let binary = contents.appendingPathComponent("MacOS/Fake")
        try Data().write(to: binary)
        #expect(AppVersion.current(bundle: Bundle(path: dir.file("Fake.app").path)!) == "1.2.3")
    }
}
