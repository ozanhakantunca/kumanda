import Foundation
import Testing
@testable import KumandaCore

// All fixtures are anonymized: example-mac.tail0000.ts.net, user@example.com, 100.64.0.1.
enum TailscaleFixtures {
    static let statusRunning = """
    {
      "Version": "1.0.0-test",
      "TUN": true,
      "BackendState": "Running",
      "HaveNodeKey": true,
      "AuthURL": "",
      "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"],
      "Self": {
        "ID": "nExample1CNTRL",
        "PublicKey": "nodekey:0000000000000000000000000000000000000000000000000000000000000000",
        "HostName": "example-mac",
        "DNSName": "example-mac.tail0000.ts.net.",
        "OS": "macOS",
        "UserID": 1001,
        "TailscaleIPs": ["100.64.0.1"],
        "Online": true
      },
      "Health": [],
      "MagicDNSSuffix": "tail0000.ts.net",
      "CurrentTailnet": { "Name": "user@example.com", "MagicDNSSuffix": "tail0000.ts.net", "MagicDNSEnabled": true },
      "CertDomains": ["example-mac.tail0000.ts.net"],
      "Peer": {
        "nodekey:1111": { "HostName": "example-phone", "DNSName": "example-phone.tail0000.ts.net.", "UserID": 1002 }
      },
      "User": {
        "1001": { "ID": 1001, "LoginName": "user@example.com", "DisplayName": "Example User" },
        "1002": { "ID": 1002, "LoginName": "other@example.com", "DisplayName": "Other User" }
      }
    }
    """

    static let statusNeedsLogin = """
    { "Version": "1.0.0-test", "BackendState": "NeedsLogin", "AuthURL": "https://login.example.com/a/abc", "Self": null, "User": null, "CertDomains": null }
    """

    static let statusNoHTTPS = statusRunning.replacingOccurrences(of: #""CertDomains": ["example-mac.tail0000.ts.net"]"#, with: #""CertDomains": null"#)

    static let serveEmpty = "{}"

    static let serveOursAndNoVNC = """
    {
      "TCP": { "6443": { "HTTPS": true }, "7443": { "HTTPS": true } },
      "Web": {
        "example-mac.tail0000.ts.net:6443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:6080" } } },
        "example-mac.tail0000.ts.net:7443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:47800" } } }
      }
    }
    """

    static let serveOnlyNoVNC = """
    {
      "TCP": { "6443": { "HTTPS": true } },
      "Web": { "example-mac.tail0000.ts.net:6443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:6080" } } } }
    }
    """

    static let servePortTakenElsewhere = """
    {
      "TCP": { "7443": { "HTTPS": true } },
      "Web": { "example-mac.tail0000.ts.net:7443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:9000" } } } }
    }
    """

    static let serveFunnel = """
    {
      "TCP": { "7443": { "HTTPS": true } },
      "Web": { "example-mac.tail0000.ts.net:7443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:47800" } } } },
      "AllowFunnel": { "example-mac.tail0000.ts.net:7443": true }
    }
    """

    static let serveTCPForward = """
    { "TCP": { "7443": { "TCPForward": "127.0.0.1:22" } } }
    """

    static let serveExtraPathHandler = """
    {
      "TCP": { "7443": { "HTTPS": true } },
      "Web": { "example-mac.tail0000.ts.net:7443": { "Handlers": {
        "/": { "Proxy": "http://127.0.0.1:47800" },
        "/other": { "Proxy": "http://127.0.0.1:9000" }
      } } }
    }
    """
}

@Suite struct TailscaleStatusParsingTests {
    @Test func runningStatus() throws {
        let status = try TailscaleStatus.parse(Data(TailscaleFixtures.statusRunning.utf8))
        #expect(status.backendState == "Running")
        #expect(status.isRunning)
        #expect(status.dnsName == "example-mac.tail0000.ts.net") // trailing dot stripped
        #expect(status.selfLogin == "user@example.com") // via User[Self.UserID]
        #expect(status.magicDNSSuffix == "tail0000.ts.net")
        #expect(status.certDomains == ["example-mac.tail0000.ts.net"])
        #expect(status.canServeHTTPS)
    }

    @Test func needsLoginHasNoHostOrLogin() throws {
        let status = try TailscaleStatus.parse(Data(TailscaleFixtures.statusNeedsLogin.utf8))
        #expect(status.backendState == "NeedsLogin")
        #expect(!status.isRunning)
        #expect(status.dnsName == nil && status.selfLogin == nil)
        #expect(status.certDomains.isEmpty && !status.canServeHTTPS)
    }

    @Test func httpsNotEnabledMeansNoCertDomains() throws {
        let status = try TailscaleStatus.parse(Data(TailscaleFixtures.statusNoHTTPS.utf8))
        #expect(status.isRunning)
        #expect(!status.canServeHTTPS)
    }

    @Test func suffixFallsBackToCurrentTailnet() throws {
        let json = #"{"BackendState":"Running","CurrentTailnet":{"MagicDNSSuffix":"tail0000.ts.net"},"Self":{"DNSName":"a.tail0000.ts.net.."}}"#
        let status = try TailscaleStatus.parse(Data(json.utf8))
        #expect(status.magicDNSSuffix == "tail0000.ts.net")
        #expect(status.dnsName == "a.tail0000.ts.net")
    }

    @Test func missingUserEntryGivesNilLogin() throws {
        let json = #"{"BackendState":"Running","Self":{"DNSName":"a.tail0000.ts.net.","UserID":5},"User":{"6":{"LoginName":"x@example.com"}}}"#
        #expect(try TailscaleStatus.parse(Data(json.utf8)).selfLogin == nil)
    }

    @Test func garbageThrows() {
        #expect(throws: TailscaleStatus.ParseError.invalidJSON) { try TailscaleStatus.parse(Data("not json".utf8)) }
        #expect(throws: TailscaleStatus.ParseError.invalidJSON) { try TailscaleStatus.parse(Data()) }
    }
}

@Suite struct ServeConfigParsingTests {
    private func config(_ json: String) throws -> ServeConfig { try ServeConfig.parse(Data(json.utf8)) }

    @Test func emptyConfig() throws {
        #expect(try config(TailscaleFixtures.serveEmpty).entries.isEmpty)
        #expect(try ServeConfig.parse(Data()).entries.isEmpty)
        #expect(try ServeConfig.parse(Data("\n".utf8)).entries.isEmpty)
        #expect(try config(TailscaleFixtures.serveEmpty).state(forPort: 7443, internalPort: 47800) == .notServed)
    }

    @Test func portsAndTargets() throws {
        let serve = try config(TailscaleFixtures.serveOursAndNoVNC)
        #expect(Set(serve.entries.keys) == [6443, 7443])
        let entry = try #require(serve.entry(port: 7443))
        #expect(entry.isHTTPS)
        #expect(entry.host == "example-mac.tail0000.ts.net")
        #expect(entry.handlers == [.init(path: "/", kind: .proxy("http://127.0.0.1:47800"))])
        #expect(serve.entry(port: 6443)?.handlers.first?.kind == .proxy("http://127.0.0.1:6080"))
    }

    @Test func stateClassification() throws {
        let both = try config(TailscaleFixtures.serveOursAndNoVNC)
        #expect(both.state(forPort: 7443, internalPort: 47800) == .ours)
        #expect(both.state(forPort: 6443, internalPort: 47800) == .foreign(description: "http://127.0.0.1:6080"))
        #expect(both.state(forPort: 8443, internalPort: 47800) == .notServed)
        #expect(both.state(forPort: 7443, internalPort: 47801) == .foreign(description: "http://127.0.0.1:47800")) // different internal port

        #expect(try config(TailscaleFixtures.serveOnlyNoVNC).state(forPort: 7443, internalPort: 47800) == .notServed)
        #expect(try config(TailscaleFixtures.servePortTakenElsewhere).state(forPort: 7443, internalPort: 47800) == .foreign(description: "http://127.0.0.1:9000"))
        #expect(try config(TailscaleFixtures.serveFunnel).state(forPort: 7443, internalPort: 47800) == .funnelEnabled)
        #expect(try config(TailscaleFixtures.serveTCPForward).state(forPort: 7443, internalPort: 47800) == .foreign(description: "TCP forward to 127.0.0.1:22"))
        // An extra handler on our port means the port is not purely ours.
        #expect(try config(TailscaleFixtures.serveExtraPathHandler).state(forPort: 7443, internalPort: 47800) == .foreign(description: "http://127.0.0.1:9000"))
    }

    @Test func foreignBeatsFunnel() throws {
        let json = """
        { "TCP": {"7443": {"HTTPS": true}}, "Web": {"h.tail0000.ts.net:7443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:1"}}}}, "AllowFunnel": {"h.tail0000.ts.net:7443": true} }
        """
        #expect(try config(json).state(forPort: 7443, internalPort: 47800) == .foreign(description: "http://127.0.0.1:1"))
    }

    @Test func staleTCPStubWithoutHandlersIsNotServed() throws {
        #expect(try config(#"{"TCP":{"7443":{"HTTPS":true}}}"#).state(forPort: 7443, internalPort: 47800) == .notServed)
    }

    @Test func nonProxyHandlersAreForeign() throws {
        let json = #"{"TCP":{"7443":{"HTTPS":true}},"Web":{"h.tail0000.ts.net:7443":{"Handlers":{"/":{"Text":"hello"}}}}}"#
        #expect(try config(json).state(forPort: 7443, internalPort: 47800) == .foreign(description: "static text"))
    }

    @Test func proxyTargetNormalization() {
        #expect(ServeConfig.isLoopbackProxy("http://127.0.0.1:47800", port: 47800))
        #expect(ServeConfig.isLoopbackProxy("http://127.0.0.1:47800/", port: 47800))
        #expect(ServeConfig.isLoopbackProxy("http://localhost:47800", port: 47800))
        #expect(ServeConfig.isLoopbackProxy("127.0.0.1:47800", port: 47800))
        #expect(!ServeConfig.isLoopbackProxy("http://127.0.0.1:47801", port: 47800))
        #expect(!ServeConfig.isLoopbackProxy("http://127.0.0.1:47800/app", port: 47800))
        #expect(!ServeConfig.isLoopbackProxy("https://127.0.0.1:47800", port: 47800))
        #expect(!ServeConfig.isLoopbackProxy("http://100.64.0.1:47800", port: 47800)) // never the Tailscale IP
        #expect(!ServeConfig.isLoopbackProxy("http://0.0.0.0:47800", port: 47800))
        #expect(!ServeConfig.isLoopbackProxy("http://example.com:47800", port: 47800))
    }

    @Test func garbageThrows() {
        #expect(throws: ServeConfig.ParseError.invalidJSON) { try ServeConfig.parse(Data("nope".utf8)) }
    }
}
