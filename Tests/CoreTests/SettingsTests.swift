import Foundation
import Testing
@testable import KumandaCore

@Suite struct SettingsTests {
    private func decode(_ json: String) -> (Settings, [String]) {
        let box = LogBox()
        let settings = Settings.decode(Data(json.utf8), log: { box.add($0) })
        return (settings, box.all)
    }

    @Test func defaults() {
        let settings = Settings()
        #expect(settings.defaultTTL == .eightHours)
        #expect(settings.servePort == 7443)
        #expect(settings.internalPort == 47800)
        #expect(settings.allowedLogins.isEmpty)
    }

    @Test func fullFile() {
        let (settings, log) = decode(#"{"defaultTTL":"1h","servePort":8443,"internalPort":50000,"allowedLogins":["a@example.com"," b@example.com "]}"#)
        #expect(settings.defaultTTL == .oneHour)
        #expect(settings.servePort == 8443)
        #expect(settings.internalPort == 50000)
        #expect(settings.allowedLogins == ["a@example.com", "b@example.com"])
        #expect(log.isEmpty)
    }

    @Test func emptyAndMissingYieldDefaults() throws {
        #expect(Settings.decode(Data()) == Settings())
        #expect(Settings.decode(Data("  \n".utf8)) == Settings())
        #expect(decode("{}").0 == Settings())
        let dir = try TempDir()
        #expect(Settings.load(from: dir.file("nope.json")) == Settings())
    }

    @Test func badFieldFallsBackWithoutResettingTheRest() {
        let (settings, log) = decode(#"{"defaultTTL":"2h","servePort":9000,"internalPort":"abc","allowedLogins":["x@example.com"]}"#)
        #expect(settings.defaultTTL == .eightHours) // bad value -> default
        #expect(settings.servePort == 9000) // untouched
        #expect(settings.internalPort == 47800)
        #expect(settings.allowedLogins == ["x@example.com"])
        #expect(log.count == 2)
    }

    @Test func unknownKeysAreLoggedAndIgnored() {
        let (settings, log) = decode(#"{"servPort":1234,"defaultTTL":"30m"}"#)
        #expect(settings.servePort == 7443)
        #expect(settings.defaultTTL == .thirtyMinutes)
        #expect(log.contains { $0.contains("servPort") })
    }

    @Test func portsMustBeIntegersInRange() {
        for bad in ["0", "65536", "-1", "7443.5", "true", "\"7443\"", "null"] {
            let (settings, log) = decode(#"{"servePort":\#(bad)}"#)
            #expect(settings.servePort == 7443, "servePort \(bad)")
            #expect(!log.isEmpty, "servePort \(bad)")
        }
        #expect(decode(#"{"servePort":1}"#).0.servePort == 1)
        #expect(decode(#"{"servePort":65535}"#).0.servePort == 65535)
    }

    @Test func samePortsAreRejected() {
        let (settings, log) = decode(#"{"servePort":9000,"internalPort":9000}"#)
        #expect(settings.servePort == 7443 && settings.internalPort == 47800)
        #expect(!log.isEmpty)
    }

    @Test func malformedFileYieldsDefaults() {
        for text in ["not json", "[1,2,3]", "\"x\"", "{"] {
            let (settings, log) = decode(text)
            #expect(settings == Settings(), "\(text)")
            #expect(!log.isEmpty)
        }
    }

    @Test func badAllowedLogins() {
        let (settings, log) = decode(#"{"allowedLogins":["ok@example.com", 5, "", null]}"#)
        #expect(settings.allowedLogins == ["ok@example.com"])
        #expect(log.count == 3)
        #expect(decode(#"{"allowedLogins":"x"}"#).0.allowedLogins.isEmpty)
    }

    @Test func configURLEnvironmentOverride() {
        #expect(Settings.configURL(environment: ["KUMANDA_CONFIG": "/tmp/x/config.json"]).path == "/tmp/x/config.json")
        #expect(Settings.configURL(environment: [:]).path.hasSuffix("/.config/kumanda/config.json"))
        #expect(Settings.configURL(environment: ["KUMANDA_CONFIG": ""]).path.hasSuffix("/.config/kumanda/config.json"))
    }

    @Test func setValuePreservesEverythingElse() throws {
        let dir = try TempDir()
        let url = dir.file("cfg/config.json")
        try Settings.setValue(8443, forKey: "servePort", in: url) // creates file and directory
        #expect(Settings.load(from: url).servePort == 8443)
        try Data(#"{"defaultTTL":"1h","servPort":1,"allowedLogins":["a@example.com"]}"#.utf8).write(to: url)
        try Settings.setValue(9443, forKey: "servePort", in: url)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        #expect(object["servPort"] as? Int == 1) // the user's typo is left alone
        #expect(object["defaultTTL"] as? String == "1h")
        #expect(object["servePort"] as? Int == 9443)
        // A file that is not an object is never overwritten.
        try Data("[1]".utf8).write(to: url)
        #expect(throws: SettingsError.self) { try Settings.setValue(1, forKey: "servePort", in: url) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "[1]")
    }
}
