import Foundation

/// Raised for a `--ttl` value that is not one of the four allowed spellings.
public struct TTLParseError: Error, Equatable, CustomStringConvertible {
    public let value: String
    public var description: String {
        "invalid --ttl value '\(value)': use one of \(LinkTTL.allowedSpellings)"
    }
}

extension LinkTTL {
    /// `30m, 1h, 8h, permanent` — used in usage errors.
    public static var allowedSpellings: String { allCases.map(\.rawValue).joined(separator: ", ") }

    /// Parses the CLI spelling. Exactly `30m|1h|8h|permanent`, case-sensitive; nothing else is accepted
    /// (no `45m`, no `1H`, no empty string).
    public static func parse(_ text: String) throws -> LinkTTL {
        guard let ttl = LinkTTL(rawValue: text) else { throw TTLParseError(value: text) }
        return ttl
    }
}
