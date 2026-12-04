import Foundation

/// Text and JSON that `kumanda` prints on stdout. Pure, so the output rules are unit-tested.
public enum CLIRender {
    public static func iso8601(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    // MARK: JSON helpers

    private static func jsonString(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    private static func jsonObject(_ pairs: [(String, String?)]) -> String {
        "{" + pairs.map { "\(jsonString($0.0)):\($0.1.map(jsonString) ?? "null")" }.joined(separator: ",") + "}"
    }

    // MARK: link

    /// `kumanda link`: the URL alone, or exactly `{"id","url","mode","expiresAt","label"}` with `--json`.
    public static func link(_ link: LinkReport, json: Bool) -> String {
        let url = link.url ?? ""
        guard json else { return url }
        return jsonObject([
            ("id", link.id), ("url", url), ("mode", link.mode.rawValue),
            ("expiresAt", link.expiresAt.map(iso8601)), ("label", link.label),
        ])
    }

    // MARK: links

    /// Tab-separated `ID MODE EXPIRES LABEL` (header included), or a JSON array. Empty input gives an empty
    /// string in the plain form (the caller says "No active links" on stderr) and `[]` in JSON.
    public static func links(_ links: [LinkReport], json: Bool) -> String {
        if json {
            return "[" + links.map { link in
                jsonObject([
                    ("id", link.id), ("mode", link.mode.rawValue), ("createdAt", link.createdAt.map(iso8601)),
                    ("expiresAt", link.expiresAt.map(iso8601)), ("label", link.label),
                ])
            }.joined(separator: ",") + "]"
        }
        guard !links.isEmpty else { return "" }
        func clean(_ text: String) -> String { text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        let rows = links.map { link in
            [link.id, link.mode.rawValue, link.expiresAt.map(iso8601) ?? "never", clean(link.label ?? "-")].joined(separator: "\t")
        }
        return (["ID\tMODE\tEXPIRES\tLABEL"] + rows).joined(separator: "\n")
    }

    // MARK: status

    public static func status(_ report: StatusReport, json: Bool) -> String {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
            return String(decoding: (try? encoder.encode(report)) ?? Data("{}".utf8), as: UTF8.self)
        }
        var lines = ["Kumanda \(report.version)", "Permissions:"]
        for permission in report.permissions {
            lines.append("  \(permission.name): \(permission.granted ? "granted" : "MISSING")")
        }
        lines.append("Tailscale:")
        lines.append("  cli: \(report.tailscale.cliPath ?? "not found")")
        lines.append("  host: \(report.tailscale.dnsName ?? "unknown")")
        lines.append("  serve: \(report.tailscale.serve.rawValue) (port \(report.tailscale.servePort))")
        if let detail = report.tailscale.detail { lines.append("  note: \(detail)") }
        lines.append("Links: \(report.activeLinks) active")
        lines.append("Viewers: \(report.viewers)")
        lines.append("Capture: \(report.capture)")
        return lines.joined(separator: "\n")
    }

    // MARK: exit codes

    /// Exit code for a failure kind.
    public static func exitCode(for kind: ControlFailure.Kind) -> Int32 {
        switch kind {
        case .usage: 64
        case .permission: 3
        case .tailscale: 4
        case .failure: 1
        }
    }

    /// The exit code `kumanda status` uses: 4 when Tailscale/serve is not ready, 3 when a permission is
    /// missing, else 0. Tailscale wins because an agent can fix it (`kumanda setup`) while a permission
    /// needs the owner at the Mac.
    public static func statusExitCode(_ report: StatusReport) -> Int32 {
        if report.tailscale.serve != .ready { return 4 }
        if !report.missingPermissions.isEmpty { return 3 }
        return 0
    }
}
