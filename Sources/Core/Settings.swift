import Foundation

/// User settings from `~/.config/kumanda/config.json` (override: `KUMANDA_CONFIG`).
///
/// Decoding is tolerant on purpose: a missing file, a malformed file, an unknown key or a bad value never
/// resets anything else. Each field that cannot be used falls back to its default and a message goes to
/// `log` (so a typo such as `"servPort"` is reported instead of silently ignored).
public struct Settings: Equatable, Sendable {
    public static let defaultServePort = 7443
    public static let defaultInternalPort = 47800

    public var defaultTTL: LinkTTL = .eightHours
    /// The HTTPS port `tailscale serve` listens on (`https://<host>:<servePort>/l/<token>`).
    public var servePort: Int = Settings.defaultServePort
    /// The loopback port Kumanda's HTTP server listens on; `tailscale serve` proxies to it.
    public var internalPort: Int = Settings.defaultInternalPort
    /// Tailscale logins allowed to open links. Empty means only the tailnet owner.
    public var allowedLogins: [String] = []

    public init() {}

    static let knownKeys: Set<String> = ["defaultTTL", "servePort", "internalPort", "allowedLogins"]

    // MARK: Location

    public static func configURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["KUMANDA_CONFIG"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/kumanda/config.json")
    }

    // MARK: Loading

    /// Reads settings from `url`. A missing file silently yields the defaults.
    public static func load(from url: URL = Settings.configURL(), log: (String) -> Void = { _ in }) -> Settings {
        guard FileManager.default.fileExists(atPath: url.path) else { return Settings() }
        do {
            return decode(try Data(contentsOf: url), log: log)
        } catch {
            log("settings: could not read \(url.lastPathComponent) (\(error.localizedDescription)); using defaults")
            return Settings()
        }
    }

    /// Field-by-field tolerant decoding of the JSON text.
    public static func decode(_ data: Data, log: (String) -> Void = { _ in }) -> Settings {
        var settings = Settings()
        guard !data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) else { return settings }
        guard let object = try? JSONSerialization.jsonObject(with: data), let dictionary = object as? [String: Any] else {
            log("settings: the config file is not a JSON object; using defaults")
            return settings
        }
        for key in dictionary.keys.sorted() where !knownKeys.contains(key) {
            log("settings: ignoring unknown key '\(key)'")
        }
        if let value = dictionary["defaultTTL"] {
            if let text = value as? String, let ttl = LinkTTL(rawValue: text) {
                settings.defaultTTL = ttl
            } else {
                log("settings: defaultTTL must be one of \(LinkTTL.allowedSpellings); using \(settings.defaultTTL.rawValue)")
            }
        }
        if let value = dictionary["servePort"] {
            if let port = validPort(value) { settings.servePort = port } else {
                log("settings: servePort must be an integer from 1 to 65535; using \(settings.servePort)")
            }
        }
        if let value = dictionary["internalPort"] {
            if let port = validPort(value) { settings.internalPort = port } else {
                log("settings: internalPort must be an integer from 1 to 65535; using \(settings.internalPort)")
            }
        }
        if settings.servePort == settings.internalPort {
            log("settings: servePort and internalPort must differ; using \(defaultServePort) and \(defaultInternalPort)")
            settings.servePort = defaultServePort
            settings.internalPort = defaultInternalPort
        }
        if let value = dictionary["allowedLogins"] {
            if let array = value as? [Any] {
                var logins: [String] = []
                for element in array {
                    if let text = (element as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty {
                        logins.append(text)
                    } else {
                        log("settings: ignoring an invalid entry in allowedLogins")
                    }
                }
                settings.allowedLogins = logins
            } else {
                log("settings: allowedLogins must be an array of strings; using an empty list")
            }
        }
        return settings
    }

    private static func validPort(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double == double.rounded(), (1...65535).contains(double) else { return nil }
        return Int(double)
    }

    // MARK: Saving

    /// Sets one key in the config file and leaves everything else exactly as the user wrote it (other keys,
    /// even unknown ones, are preserved). Creates the file when missing. Refuses to touch a file that is
    /// not a JSON object.
    public static func setValue(_ value: Any, forKey key: String, in url: URL = Settings.configURL()) throws {
        var dictionary: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: data), let existing = object as? [String: Any] else {
                throw SettingsError.notAnObject(url.lastPathComponent)
            }
            dictionary = existing
        }
        dictionary[key] = value
        let data = try JSONSerialization.data(withJSONObject: dictionary, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

public enum SettingsError: Error, CustomStringConvertible {
    case notAnObject(String)
    public var description: String {
        switch self {
        case .notAnObject(let name): "\(name) is not a JSON object; fix or remove it, then try again"
        }
    }
}
