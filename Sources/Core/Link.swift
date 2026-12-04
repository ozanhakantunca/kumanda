import Foundation

// Link lifetimes and modes, shared by the app, the CLI and the server.

/// How long a link stays valid. The raw values are the CLI spellings (`--ttl 30m|1h|8h|permanent`).
public enum LinkTTL: String, CaseIterable, Codable, Sendable {
    case thirtyMinutes = "30m"
    case oneHour = "1h"
    case eightHours = "8h"
    case permanent

    /// nil for a permanent link.
    public var duration: TimeInterval? {
        switch self {
        case .thirtyMinutes: 30 * 60
        case .oneHour: 60 * 60
        case .eightHours: 8 * 60 * 60
        case .permanent: nil
        }
    }
}

public enum LinkMode: String, Codable, Sendable {
    case control
    case viewOnly = "view-only"
}
