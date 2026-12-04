import Foundation
import Testing
@testable import KumandaCore

@Suite struct TTLParsingTests {
    @Test(arguments: ["30m", "1h", "8h", "permanent"])
    func validSpellings(text: String) throws {
        #expect(try LinkTTL.parse(text).rawValue == text)
    }

    @Test(arguments: ["", "45m", "2h", "1H", "30M", "Permanent", "forever", "never", "30", "1 h", " 8h", "8h ", "0", "1d"])
    func invalidSpellings(text: String) {
        #expect(throws: TTLParseError(value: text)) { try LinkTTL.parse(text) }
    }

    @Test func errorListsTheFour() {
        let message = TTLParseError(value: "5m").description
        for spelling in ["30m", "1h", "8h", "permanent"] { #expect(message.contains(spelling)) }
        #expect(LinkTTL.allowedSpellings == "30m, 1h, 8h, permanent")
    }
}

@Suite struct CLIParserTests {
    private func parse(_ arguments: String...) -> Result<CLICommand, CLIUsageError> { CLIParser.parse(arguments) }
    private func command(_ arguments: String...) throws -> CLICommand { try CLIParser.parse(arguments).get() }
    private func usageMessage(_ arguments: String...) -> String? {
        if case .failure(let error) = CLIParser.parse(arguments) { return error.message }
        return nil
    }

    @Test func help() throws {
        #expect(CLIParser.parse([]) == .success(.help))
        #expect(try command("--help") == .help)
        #expect(try command("-h") == .help)
        #expect(try command("link", "--help") == .help)
        #expect(CLIParser.help.contains("kumanda link"))
    }

    @Test func version() throws {
        #expect(try command("--version") == .version)
        #expect(usageMessage("--version", "x") != nil)
    }

    @Test func linkDefaults() throws {
        #expect(try command("link") == .link(ttl: nil, mode: .control, label: nil, json: false))
    }

    @Test func linkOptions() throws {
        #expect(try command("link", "--ttl", "30m", "--view-only", "--label", "phone call", "--json")
            == .link(ttl: .thirtyMinutes, mode: .viewOnly, label: "phone call", json: true))
        #expect(try command("link", "--ttl=permanent", "--label=x y")
            == .link(ttl: .permanent, mode: .control, label: "x y", json: false))
        #expect(try command("link", "--json", "--ttl", "1h") == .link(ttl: .oneHour, mode: .control, label: nil, json: true))
        for ttl in LinkTTL.allCases {
            #expect(try command("link", "--ttl", ttl.rawValue) == .link(ttl: ttl, mode: .control, label: nil, json: false))
        }
    }

    @Test func badTTLListsTheFourValues() {
        let message = usageMessage("link", "--ttl", "2h")
        #expect(message?.contains("2h") == true)
        for spelling in ["30m", "1h", "8h", "permanent"] { #expect(message?.contains(spelling) == true) }
        #expect(usageMessage("link", "--ttl") != nil)
        #expect(usageMessage("link", "--ttl", "--json") != nil)
        #expect(usageMessage("link", "--ttl=") != nil)
    }

    @Test func badLinkFlags() {
        #expect(usageMessage("link", "--bogus") != nil)
        #expect(usageMessage("link", "-x") != nil)
        #expect(usageMessage("link", "extra") != nil)
        #expect(usageMessage("link", "--label") != nil)
        #expect(usageMessage("link", "--label", "  ") != nil)
        #expect(usageMessage("link", "--json=1") != nil)
        #expect(usageMessage("link", "--ttl", "1h", "--ttl", "8h") != nil)
        #expect(usageMessage("link", "--view-only", "--view-only") != nil)
    }

    @Test func links() throws {
        #expect(try command("links") == .links(json: false))
        #expect(try command("links", "--json") == .links(json: true))
        #expect(usageMessage("links", "--ttl", "1h") != nil)
        #expect(usageMessage("links", "x") != nil)
    }

    @Test func revoke() throws {
        #expect(try command("revoke", "ABCD2345") == .revoke(.id("ABCD2345")))
        #expect(try command("revoke", "--all") == .revoke(.all))
        #expect(usageMessage("revoke") != nil)
        #expect(usageMessage("revoke", "--all", "ABCD2345") != nil)
        #expect(usageMessage("revoke", "a", "b") != nil)
        #expect(usageMessage("revoke", "--bogus") != nil)
    }

    @Test func status() throws {
        #expect(try command("status") == .status(json: false))
        #expect(try command("status", "--json") == .status(json: true))
        #expect(usageMessage("status", "--all") != nil)
    }

    @Test func setup() throws {
        #expect(try command("setup") == .setup(port: nil, remove: false))
        #expect(try command("setup", "--port", "8443") == .setup(port: 8443, remove: false))
        #expect(try command("setup", "--port=8443", "--remove") == .setup(port: 8443, remove: true))
        #expect(try command("setup", "--remove") == .setup(port: nil, remove: true))
        for bad in ["0", "65536", "abc", "-1", "1.5", ""] {
            #expect(usageMessage("setup", "--port=\(bad)") != nil, "port \(bad)")
        }
        #expect(usageMessage("setup", "--port") != nil)
        #expect(usageMessage("setup", "now") != nil)
    }

    @Test func open() throws {
        #expect(try command("open") == .open)
        #expect(usageMessage("open", "x") != nil)
    }

    @Test func unknownCommandsAndOptions() {
        #expect(usageMessage("frobnicate")?.contains("frobnicate") == true)
        #expect(usageMessage("--frobnicate") != nil)
        #expect(usageMessage("--run-app", "link") != nil)
    }
}

@Suite struct CLIRenderTests {
    private let expires = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func linkPlainIsOnlyTheURL() {
        let link = LinkReport(id: "ABCD2345", mode: .control, label: nil, expiresAt: expires, url: "https://example-mac.tail0000.ts.net:7443/l/TOKEN")
        #expect(CLIRender.link(link, json: false) == "https://example-mac.tail0000.ts.net:7443/l/TOKEN")
    }

    @Test func linkJSONHasExactlyTheDocumentedKeys() throws {
        let link = LinkReport(id: "ABCD2345", mode: .viewOnly, label: "a \"quoted\" label", expiresAt: expires, url: "https://example-mac.tail0000.ts.net:7443/l/TOKEN")
        let text = CLIRender.link(link, json: true)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "url", "mode", "expiresAt", "label"])
        #expect(object["id"] as? String == "ABCD2345")
        #expect(object["url"] as? String == "https://example-mac.tail0000.ts.net:7443/l/TOKEN")
        #expect(object["mode"] as? String == "view-only")
        #expect(object["label"] as? String == "a \"quoted\" label")
        let expiresText = try #require(object["expiresAt"] as? String)
        #expect(expiresText == "2027-01-15T08:00:00Z")
        #expect(!text.contains("\\/")) // slashes are not escaped
        #expect(!text.contains("\n"))
    }

    @Test func permanentLinkHasNullExpiryAndNullLabel() throws {
        let link = LinkReport(id: "ABCD2345", mode: .control, label: nil, expiresAt: nil, url: "https://example-mac.tail0000.ts.net:7443/l/T")
        let text = CLIRender.link(link, json: true)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "url", "mode", "expiresAt", "label"])
        #expect(object["expiresAt"] is NSNull)
        #expect(object["label"] is NSNull)
        #expect(text.hasPrefix(#"{"id":"ABCD2345","url":"#)) // fixed key order
    }

    @Test func linksOutput() throws {
        let links = [
            LinkReport(id: "AAAAAAAA", mode: .control, label: "a\tb", createdAt: expires, expiresAt: nil),
            LinkReport(id: "BBBBBBBB", mode: .viewOnly, label: nil, createdAt: expires, expiresAt: expires),
        ]
        let plain = CLIRender.links(links, json: false).split(separator: "\n").map(String.init)
        #expect(plain[0] == "ID\tMODE\tEXPIRES\tLABEL")
        #expect(plain[1] == "AAAAAAAA\tcontrol\tnever\ta b")
        #expect(plain[2] == "BBBBBBBB\tview-only\t2027-01-15T08:00:00Z\t-")
        #expect(CLIRender.links([], json: false) == "")
        #expect(CLIRender.links([], json: true) == "[]")
        let array = try #require(try JSONSerialization.jsonObject(with: Data(CLIRender.links(links, json: true).utf8)) as? [[String: Any]])
        #expect(array.count == 2)
        #expect(Set(array[0].keys) == ["id", "mode", "createdAt", "expiresAt", "label"])
        #expect(array[0]["expiresAt"] is NSNull)
        // No url or token field in listings.
        #expect(array.allSatisfy { $0["url"] == nil && $0["token"] == nil })
    }

    private func report(serve: TailscaleReadiness = .ready, granted: Bool = true) -> StatusReport {
        StatusReport(
            version: "0.1.0",
            permissions: [.init(name: "screen-recording", granted: true), .init(name: "accessibility", granted: granted)],
            tailscale: .init(cliPath: "/opt/homebrew/bin/tailscale", dnsName: "example-mac.tail0000.ts.net", serve: serve, servePort: 7443, detail: nil),
            activeLinks: 2, viewers: 0, capture: "not-implemented"
        )
    }

    @Test func statusText() {
        let text = CLIRender.status(report(), json: false)
        #expect(text.contains("Kumanda 0.1.0"))
        #expect(text.contains("screen-recording: granted"))
        #expect(text.contains("serve: ready (port 7443)"))
        #expect(text.contains("Links: 2 active"))
        #expect(text.contains("Capture: not-implemented"))
        #expect(CLIRender.status(report(granted: false), json: false).contains("accessibility: MISSING"))
    }

    @Test func statusJSONRoundTrips() throws {
        let original = report(serve: .notConfigured, granted: false)
        let decoded = try JSONDecoder().decode(StatusReport.self, from: Data(CLIRender.status(original, json: true).utf8))
        #expect(decoded == original)
        #expect(CLIRender.status(original, json: true).contains("\"serve\" : \"not-configured\""))
    }

    @Test func exitCodes() {
        #expect(CLIRender.exitCode(for: .usage) == 64)
        #expect(CLIRender.exitCode(for: .permission) == 3)
        #expect(CLIRender.exitCode(for: .tailscale) == 4)
        #expect(CLIRender.exitCode(for: .failure) == 1)
        #expect(CLIRender.statusExitCode(report()) == 0)
        #expect(CLIRender.statusExitCode(report(granted: false)) == 3)
        #expect(CLIRender.statusExitCode(report(serve: .notConfigured)) == 4)
        #expect(CLIRender.statusExitCode(report(serve: .portInUse, granted: false)) == 4)
    }
}

@Suite struct ControlProtocolTests {
    @Test func requestRoundTrip() throws {
        let request = ControlRequest(command: .link, ttl: .oneHour, mode: .viewOnly, label: "x")
        let decoded = try ControlProtocol.decode(ControlRequest.self, from: ControlProtocol.encode(request))
        #expect(decoded == request)
        #expect(decoded.v == ControlProtocol.version)
    }

    @Test func validation() throws {
        try ControlRequest(command: .link).validate()
        try ControlRequest(command: .link, ttl: .permanent, mode: .control, label: "x").validate()
        try ControlRequest(command: .links).validate()
        try ControlRequest(command: .revoke, id: "ABCD2345").validate()
        try ControlRequest(command: .revoke, all: true).validate()
        try ControlRequest(command: .setup, port: 8443, remove: true).validate()
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .links, ttl: .oneHour).validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .revoke).validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .revoke, id: "A", all: true).validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .revoke, id: "").validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .setup, port: 0).validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .link, port: 80).validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .status, label: "x").validate() }
    }

    @Test func unknownCommandFailsToDecode() {
        #expect(throws: (any Error).self) { try ControlProtocol.decode(ControlRequest.self, from: Data(#"{"v":1,"command":"nuke"}"#.utf8)) }
    }

    @Test func responseCarriesFailureKind() throws {
        let response = ControlResponse.failure(.tailscale, "run `kumanda setup`")
        let decoded = try ControlProtocol.decode(ControlResponse.self, from: ControlProtocol.encode(response))
        #expect(decoded.ok == false && decoded.error?.kind == .tailscale)
    }
}
