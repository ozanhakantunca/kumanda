import Foundation
import KumandaCore
import KumandaSystem
import Testing
@testable import Kumanda

@MainActor @Suite(.serialized) struct ControlPlaneTests {
    // MARK: createLink

    @Test func createLinkBuildsTheURLAndStoresOnlyTheHash() async throws {
        let rig = try ControlRig()
        await rig.plane.refreshTailscale()
        let created = try rig.plane.createLink(ttl: .oneHour, mode: .viewOnly, label: "phone")
        let text = created.url.absoluteString
        #expect(text.hasPrefix("https://\(FakeTailscale.host):7443/l/"))
        let token = String(text.dropFirst("https://\(FakeTailscale.host):7443/l/".count))
        #expect(token.count == 22)
        #expect(rig.store.validate(token: token)?.id == created.id)
        #expect(created.mode == .viewOnly)
        #expect(created.expiresAt == rig.clock.now().addingTimeInterval(3600))
        let fileText = try String(contentsOf: rig.dir.file("data/links.json"), encoding: .utf8)
        #expect(!fileText.contains(token))
        #expect(!rig.log.all.contains { $0.contains(token) }) // tokens are never logged
    }

    @Test func createLinkWithoutACachedSnapshotAsksTailscale() throws {
        let rig = try ControlRig()
        let created = try rig.plane.createLink(ttl: .permanent, mode: .control, label: nil)
        #expect(created.expiresAt == nil)
        #expect(rig.tailscale.calls.contains(["status", "--json"]))
    }

    @Test func permanentAndCustomPortURL() throws {
        let rig = try ControlRig(tailscale: FakeTailscale(serve: [8443: "http://127.0.0.1:47800"]), config: #"{"servePort":8443}"#)
        let created = try rig.plane.createLink(ttl: .permanent, mode: .control, label: nil)
        #expect(created.url.absoluteString.hasPrefix("https://\(FakeTailscale.host):8443/l/"))
    }

    @Test func defaultTTLComesFromSettings() throws {
        #expect(try ControlRig().plane.defaultTTL == .eightHours)
        #expect(try ControlRig(config: #"{"defaultTTL":"30m"}"#).plane.defaultTTL == .thirtyMinutes)
        #expect(try ControlRig(config: #"{"defaultTTL":"bogus"}"#).plane.defaultTTL == .eightHours)
    }

    @Test func tailscaleMissingSaysWhatToRun() throws {
        let rig = try ControlRig(bridge: missingTailscaleBridge())
        do {
            _ = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
            Issue.record("expected a failure")
        } catch let error as ControlPlaneError {
            #expect(error == .tailscaleNotInstalled)
            #expect(error.kind == .tailscale)
            #expect(error.english.contains("kumanda setup"))
            #expect(error.localizedDescription.contains("kumanda setup"))
        }
        #expect(rig.store.list().isEmpty)
    }

    @Test func serveNotConfiguredSaysWhatToRun() throws {
        let rig = try ControlRig(tailscale: FakeTailscale(serve: [6443: "http://127.0.0.1:6080"]))
        do {
            _ = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
            Issue.record("expected a failure")
        } catch let error as ControlPlaneError {
            #expect(error == .serveNotConfigured(port: 7443))
            #expect(error.english.contains("kumanda setup") && error.english.contains("7443"))
        }
        #expect(rig.store.list().isEmpty)
    }

    @Test func portUsedByAnotherBackendIsReportedNotOverwritten() throws {
        let rig = try ControlRig(tailscale: FakeTailscale(serve: [7443: "http://127.0.0.1:9000"]))
        #expect(throws: ControlPlaneError.portInUse(port: 7443, target: "http://127.0.0.1:9000")) {
            try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        }
        #expect(rig.tailscale.mutations.isEmpty)
    }

    @Test func funnelOnOurPortBlocksLinks() throws {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:47800"])
        fake.funnel = [7443]
        let rig = try ControlRig(tailscale: fake)
        #expect(throws: ControlPlaneError.funnelEnabled(port: 7443)) { try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil) }
    }

    @Test func missingPermissionsAreNamed() throws {
        let rig = try ControlRig(granted: [.accessibility])
        do {
            _ = try rig.plane.createLink(ttl: .oneHour, mode: .viewOnly, label: nil)
            Issue.record("expected a failure")
        } catch let error as ControlPlaneError {
            #expect(error == .permissionMissing([.screenRecording]))
            #expect(error.kind == .permission)
            #expect(error.english.contains("Screen Recording"))
        }
        #expect(rig.store.list().isEmpty)
    }

    @Test func controlLinksNeedAccessibilityViewOnlyDoesNot() throws {
        let rig = try ControlRig(granted: [.screenRecording])
        #expect(throws: ControlPlaneError.permissionMissing([.accessibility])) {
            try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        }
        _ = try rig.plane.createLink(ttl: .oneHour, mode: .viewOnly, label: nil)
    }

    @Test func tailscaleIsCheckedBeforePermissions() throws {
        let rig = try ControlRig(bridge: missingTailscaleBridge(), granted: [])
        #expect(throws: ControlPlaneError.tailscaleNotInstalled) { try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil) }
    }

    @Test func revoke() throws {
        let rig = try ControlRig()
        let a = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        _ = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        _ = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        #expect(rig.plane.revoke(id: a.id))
        #expect(!rig.plane.revoke(id: a.id))
        #expect(rig.plane.revokeAll() == 2)
        #expect(rig.plane.revokeAll() == 0)
    }

    @Test func errorsHaveReadableDescriptions() {
        let errors: [ControlPlaneError] = [
            .tailscaleNotInstalled, .tailscaleNotRunning(state: "Stopped"), .httpsNotEnabled, .serveNotConfigured(port: 7443),
            .portInUse(port: 7443, target: "x"), .portNotOurs(port: 6443, target: "y"), .funnelEnabled(port: 7443),
            .tailscaleFailed("boom"), .permissionMissing([.screenRecording, .accessibility]), .storage("disk full"),
        ]
        for error in errors {
            #expect(!(error.errorDescription ?? "").isEmpty)
            #expect(error.english == error.localizedDescription) // unbundled: both are the English text
            #expect(!error.english.contains("%"), "unformatted placeholder in \(error.english)")
        }
        #expect(ControlPlaneError.permissionMissing([.screenRecording, .accessibility]).english.contains("Screen Recording, Accessibility"))
    }

    // MARK: statusSummary

    @Test func statusSummaryLines() async throws {
        let rig = try ControlRig()
        #expect(rig.plane.statusSummary() == "Checking Tailscale…")
        await rig.plane.refreshTailscale()
        #expect(rig.plane.statusSummary() == "Ready")
        _ = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        #expect(rig.plane.statusSummary() == "Ready · 1 active link")
        _ = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        #expect(rig.plane.statusSummary() == "Ready · 2 active links")

        rig.granted.revoke(.screenRecording)
        #expect(rig.plane.statusSummary() == "Missing permission: Screen Recording")
        rig.granted.revoke(.accessibility)
        #expect(rig.plane.statusSummary() == "Missing permission: Screen Recording, Accessibility")
        rig.granted.grant(.screenRecording)
        rig.granted.grant(.accessibility)

        rig.tailscale.serve = [:]
        await rig.plane.refreshTailscale()
        #expect(rig.plane.statusSummary() == "Tailscale not set up")
        rig.tailscale.serve = [7443: "http://127.0.0.1:9"]
        await rig.plane.refreshTailscale()
        #expect(rig.plane.statusSummary() == "Port 7443 is used by something else")
        rig.tailscale.serve = [7443: "http://127.0.0.1:47800"]
        rig.tailscale.funnel = [7443]
        await rig.plane.refreshTailscale()
        #expect(rig.plane.statusSummary() == "Port 7443 is public (Funnel)")
    }

    @Test func statusSummaryNeverRunsTailscale() throws {
        let rig = try ControlRig()
        _ = rig.plane.statusSummary()
        #expect(rig.tailscale.calls.isEmpty)
    }

    @Test func statusSummaryWithNoTailscale() async throws {
        let rig = try ControlRig(bridge: missingTailscaleBridge())
        await rig.plane.refreshTailscale()
        #expect(rig.plane.statusSummary() == "Tailscale not set up")
    }

    // MARK: status report

    @Test func statusReport() async throws {
        let rig = try ControlRig(granted: [.screenRecording])
        _ = try rig.plane.createLink(ttl: .oneHour, mode: .viewOnly, label: nil)
        let report = await rig.plane.statusReport()
        #expect(report.version == "9.9.9")
        #expect(report.permissions == [.init(name: "screen-recording", granted: true), .init(name: "accessibility", granted: false)])
        #expect(report.tailscale.cliPath == "/fake/tailscale")
        #expect(report.tailscale.dnsName == FakeTailscale.host)
        #expect(report.tailscale.serve == .ready && report.tailscale.servePort == 7443 && report.tailscale.detail == nil)
        #expect(report.activeLinks == 1)
        #expect(report.viewers == 0)
        #expect(report.capture == "not-started")
    }

    @Test func statusReportWhenNotReady() async throws {
        let rig = try ControlRig(tailscale: FakeTailscale())
        let report = await rig.plane.statusReport()
        #expect(report.tailscale.serve == .notConfigured)
        #expect(report.tailscale.detail?.contains("kumanda setup") == true)
        let missing = try ControlRig(bridge: missingTailscaleBridge())
        let missingReport = await missing.plane.statusReport()
        #expect(missingReport.tailscale.serve == .notInstalled && missingReport.tailscale.cliPath == nil)
    }

    // MARK: setup

    @Test func setupServeIsIdempotent() async throws {
        let fake = FakeTailscale(serve: [6443: "http://127.0.0.1:6080"])
        let rig = try ControlRig(tailscale: fake)
        try await rig.plane.setupServe()
        try await rig.plane.setupServe()
        #expect(fake.mutations == [["serve", "--bg", "--https=7443", "http://127.0.0.1:47800"]])
        #expect(fake.serve[6443] == "http://127.0.0.1:6080")
        #expect(rig.plane.statusSummary() == "Ready")
    }

    @Test func setupServeRefusesAForeignPort() async throws {
        let fake = FakeTailscale(serve: [7443: "http://127.0.0.1:9000"])
        let rig = try ControlRig(tailscale: fake)
        await #expect(throws: ControlPlaneError.portInUse(port: 7443, target: "http://127.0.0.1:9000")) { try await rig.plane.setupServe() }
        #expect(fake.mutations.isEmpty)
    }

    @Test func setupWithANewPortUpdatesOnlyThatConfigKey() async throws {
        let fake = FakeTailscale()
        let rig = try ControlRig(tailscale: fake, config: #"{"defaultTTL":"1h","servPort":1}"#)
        try await rig.plane.setup(port: 8443)
        #expect(rig.plane.servePort == 8443)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: rig.configURL)) as! [String: Any]
        #expect(object["servePort"] as? Int == 8443 && object["defaultTTL"] as? String == "1h" && object["servPort"] as? Int == 1)
        #expect(fake.mutations == [["serve", "--bg", "--https=8443", "http://127.0.0.1:47800"]])
        let created = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: nil)
        #expect(created.url.absoluteString.contains(":8443/l/"))
    }

    @Test func setupRefusesTheInternalPort() async throws {
        let rig = try ControlRig()
        await #expect(throws: ControlPlaneError.self) { try await rig.plane.setup(port: 47800) }
        #expect(rig.tailscale.mutations.isEmpty)
    }

    @Test func removeServeOnlyTouchesOurEntry() async throws {
        let fake = FakeTailscale(serve: [6443: "http://127.0.0.1:6080", 7443: "http://127.0.0.1:47800"])
        let rig = try ControlRig(tailscale: fake)
        #expect(try await rig.plane.removeServe(port: 7443) == .changed)
        #expect(fake.serve == [6443: "http://127.0.0.1:6080"])
        #expect(try await rig.plane.removeServe(port: 7443) == .unchanged)
        await #expect(throws: ControlPlaneError.portNotOurs(port: 6443, target: "http://127.0.0.1:6080")) { try await rig.plane.removeServe(port: 6443) }
        #expect(fake.serve == [6443: "http://127.0.0.1:6080"])
        #expect(fake.mutations == [["serve", "--https=7443", "off"]])
    }

    // MARK: control socket (end to end through the CLI client)

    @Test func startOpensTheSocketAndStopRemovesIt() async throws {
        let rig = try ControlRig()
        rig.plane.start()
        defer { rig.plane.stop() }
        #expect(rig.plane.isServingControlSocket)
        var info = stat()
        #expect(lstat(rig.socketPath, &info) == 0 && info.st_mode & 0o777 == 0o600)
        rig.plane.stop()
        #expect(lstat(rig.socketPath, &info) != 0)
        #expect(!rig.plane.isServingControlSocket)
    }

    @Test func linkCommandPrintsOnlyTheURL() async throws {
        let rig = try ControlRig()
        rig.plane.start()
        defer { rig.plane.stop() }
        let result = try await rig.run(.link(ttl: .thirtyMinutes, mode: .control, label: "agent", json: false))
        #expect(result.code == 0)
        #expect(result.err.isEmpty)
        #expect(result.out.hasPrefix("https://\(FakeTailscale.host):7443/l/") && !result.out.contains("\n") && !result.out.contains(" "))
        let token = String(result.out.dropFirst("https://\(FakeTailscale.host):7443/l/".count))
        let link = try #require(rig.store.validate(token: token))
        #expect(link.label == "agent" && link.ttl == .thirtyMinutes)
        #expect(!rig.log.all.contains { $0.contains(token) })
    }

    @Test func linkCommandDefaultsToTheConfiguredTTL() async throws {
        let rig = try ControlRig(config: #"{"defaultTTL":"1h"}"#)
        rig.plane.start()
        defer { rig.plane.stop() }
        let result = try await rig.run(.link(ttl: nil, mode: .control, label: nil, json: true))
        #expect(result.code == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "url", "mode", "expiresAt", "label"])
        #expect(object["mode"] as? String == "control")
        #expect(object["label"] is NSNull)
        #expect(object["expiresAt"] as? String == CLIRender.iso8601(rig.clock.now().addingTimeInterval(3600)))
        #expect(rig.store.list().first?.ttl == .oneHour)
    }

    @Test func linkCommandExitCodes() async throws {
        // 4: Tailscale not ready
        let notReady = try ControlRig(tailscale: FakeTailscale())
        notReady.plane.start()
        let a = try await notReady.run(.link(ttl: nil, mode: .control, label: nil, json: false))
        notReady.plane.stop()
        #expect(a.code == 4 && a.out.isEmpty && a.err.contains("kumanda setup"))

        // 4: Tailscale missing
        let missing = try ControlRig(bridge: missingTailscaleBridge())
        missing.plane.start()
        let b = try await missing.run(.link(ttl: nil, mode: .control, label: nil, json: false))
        missing.plane.stop()
        #expect(b.code == 4 && b.err.contains("Tailscale was not found"))

        // 3: permission missing, named on stderr
        let noPermission = try ControlRig(granted: [])
        noPermission.plane.start()
        let c = try await noPermission.run(.link(ttl: nil, mode: .control, label: nil, json: false))
        noPermission.plane.stop()
        #expect(c.code == 3 && c.out.isEmpty && c.err.contains("Screen Recording") && c.err.contains("Accessibility"))
        #expect(noPermission.store.list().isEmpty)
    }

    @Test func linksAndRevokeCommands() async throws {
        let rig = try ControlRig()
        rig.plane.start()
        defer { rig.plane.stop() }
        let empty = try await rig.run(.links(json: false))
        #expect(empty.code == 0 && empty.out.isEmpty && empty.err == "No active links.")
        let emptyJSON = try await rig.run(.links(json: true))
        #expect(emptyJSON.out == "[]")

        let first = try rig.plane.createLink(ttl: .oneHour, mode: .control, label: "one")
        _ = try rig.plane.createLink(ttl: .permanent, mode: .viewOnly, label: nil)
        let listed = try await rig.run(.links(json: false))
        #expect(listed.out.contains(first.id) && listed.out.hasPrefix("ID\tMODE\tEXPIRES\tLABEL"))
        #expect(!listed.out.contains("/l/")) // listings never carry URLs or tokens
        let json = try await rig.run(.links(json: true))
        let array = try #require(try JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [[String: Any]])
        #expect(array.count == 2)

        let revoked = try await rig.run(.revoke(.id(first.id)))
        #expect(revoked.code == 0 && revoked.out.isEmpty && revoked.err.contains(first.id))
        let again = try await rig.run(.revoke(.id(first.id)))
        #expect(again.code == 1 && again.err.contains("No active link"))
        let all = try await rig.run(.revoke(.all))
        #expect(all.code == 0 && all.err == "Revoked 1 link.")
        #expect(rig.store.list().isEmpty)
    }

    @Test func statusCommand() async throws {
        let rig = try ControlRig()
        rig.plane.start()
        defer { rig.plane.stop() }
        let ok = try await rig.run(.status(json: false))
        #expect(ok.code == 0 && ok.out.contains("Kumanda 9.9.9") && ok.out.contains("serve: ready (port 7443)") && ok.err.isEmpty)

        rig.granted.revoke(.accessibility)
        let permission = try await rig.run(.status(json: false))
        #expect(permission.code == 3 && permission.out.contains("accessibility: MISSING") && permission.err.contains("accessibility"))

        rig.tailscale.serve = [:]
        let serve = try await rig.run(.status(json: true))
        #expect(serve.code == 4)
        let report = try JSONDecoder().decode(StatusReport.self, from: Data(serve.out.utf8))
        #expect(report.tailscale.serve == .notConfigured && report.viewers == 0 && report.capture == "not-started")
    }

    @Test func setupCommand() async throws {
        let fake = FakeTailscale(serve: [6443: "http://127.0.0.1:6080"])
        let rig = try ControlRig(tailscale: fake)
        rig.plane.start()
        defer { rig.plane.stop() }
        let first = try await rig.run(.setup(port: nil, remove: false))
        #expect(first.code == 0 && first.out.isEmpty && first.err.contains("now serves Kumanda on port 7443"))
        let second = try await rig.run(.setup(port: nil, remove: false))
        #expect(second.code == 0 && second.err.contains("already serves"))
        #expect(fake.mutations.count == 1)

        let foreign = try await rig.run(.setup(port: 6443, remove: false))
        #expect(foreign.code == 4 && foreign.err.contains("6443"))
        let removeForeign = try await rig.run(.setup(port: 6443, remove: true))
        #expect(removeForeign.code == 4 && removeForeign.err.contains("left alone"))
        #expect(fake.serve[6443] == "http://127.0.0.1:6080")

        let remove = try await rig.run(.setup(port: nil, remove: true))
        #expect(remove.code == 0 && remove.err.contains("Removed"))
        #expect(fake.serve == [6443: "http://127.0.0.1:6080"])
        let removeAgain = try await rig.run(.setup(port: nil, remove: true))
        #expect(removeAgain.code == 0 && removeAgain.err.contains("nothing to remove"))
    }

    @Test func openCommandCallsTheHandler() async throws {
        let rig = try ControlRig()
        var opened = 0
        rig.plane.openSettingsHandler = { opened += 1 }
        rig.plane.start()
        defer { rig.plane.stop() }
        let result = try await rig.run(.open)
        #expect(result.code == 0 && result.out.isEmpty)
        #expect(opened == 1)
    }

    @Test func malformedAndMismatchedRequestsAreRejectedPolitely() async throws {
        let rig = try ControlRig()
        rig.plane.start()
        defer { rig.plane.stop() }
        let path = rig.socketPath
        for payload in ["not json", #"{"command":"link","port":5}"#, #"{"v":1,"command":"revoke"}"#, #"{"v":1,"command":"nuke"}"#] {
            let data = try await blocking { try CLISocket.exchange(Data(payload.utf8), path: path, verifyPeer: { _ in true }) }
            let response = try ControlProtocol.decode(ControlResponse.self, from: data)
            #expect(!response.ok && response.error?.kind == .usage && response.error?.message == "Invalid control request.")
        }
        let old = Data(#"{"v":99,"command":"links"}"#.utf8)
        let data = try await blocking { try CLISocket.exchange(old, path: path, verifyPeer: { _ in true }) }
        let response = try ControlProtocol.decode(ControlResponse.self, from: data)
        #expect(!response.ok && response.error?.message.contains("protocol") == true)
        #expect(rig.store.list().isEmpty)
    }

    // MARK: auto-start

    @Test func autoStartWaitsForTheSocket() async throws {
        let rig = try ControlRig()
        let plane = rig.plane
        var client = rig.client(autoStart: true)
        let launched = LaunchCounter()
        // "Launching the app" starts the control plane a moment later, like LaunchServices would.
        client.launch = {
            launched.hit()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { plane.start() } }
            return .launched
        }
        client.startupTimeout = 5
        let result = try await rig.run(.links(json: true), client: client)
        defer { plane.stop() }
        #expect(result.code == 0 && result.out == "[]")
        #expect(launched.count == 1)
    }

    @Test func notInstalledExits2() async throws {
        let rig = try ControlRig()
        var client = rig.client(autoStart: true)
        client.launch = { .notInstalled }
        let result = try await rig.run(.links(json: false), client: client)
        #expect(result.code == 2 && result.out.isEmpty)
        #expect(result.err.contains("not installed") && result.err.contains("Install"))
    }

    @Test func appThatNeverAnswersExits2() async throws {
        let rig = try ControlRig()
        var client = rig.client(autoStart: true)
        client.launch = { .launched }
        client.startupTimeout = 0.5
        let result = try await rig.run(.links(json: false), client: client)
        #expect(result.code == 2 && result.err.contains("did not answer"))
    }

    @Test func launchFailureExits2() async throws {
        let rig = try ControlRig()
        var client = rig.client(autoStart: true)
        client.launch = { .failed("boom") }
        let result = try await rig.run(.status(json: false), client: client)
        #expect(result.code == 2 && result.err.contains("boom"))
    }

    @Test func noAutoStartWhenSocketIsOverridden() async throws {
        let rig = try ControlRig()
        var client = rig.client(autoStart: false)
        client.launch = { Issue.record("must not launch"); return .launched }
        let result = try await rig.run(.links(json: false), client: client)
        #expect(result.code == 2 && result.err.contains("not running"))
    }

    @Test func unreachableOrWrongPeerIsNotAnExit2() async throws {
        let rig = try ControlRig()
        rig.plane.start()
        defer { rig.plane.stop() }
        var client = rig.client(autoStart: true)
        client.verifyPeer = { _ in false }
        client.launch = { Issue.record("must not launch when something answers"); return .launched }
        let result = try await rig.run(.links(json: false), client: client)
        #expect(result.code == 1 && result.err.contains("not this copy of Kumanda"))
    }
}

final class LaunchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func hit() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
