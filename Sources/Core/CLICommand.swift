import Foundation

/// What `kumanda <arguments>` asks for. Produced by `CLIParser`, which is pure.
public enum CLICommand: Equatable, Sendable {
    public enum RevokeTarget: Equatable, Sendable {
        case id(String)
        case all
    }

    case link(ttl: LinkTTL?, mode: LinkMode, label: String?, json: Bool)
    case links(json: Bool)
    case revoke(RevokeTarget)
    case status(json: Bool)
    case setup(port: Int?, remove: Bool)
    case open
    /// `login-item [on|off]`; nil only reports the state.
    case loginItem(enable: Bool?)
    case help
    case version
}

/// A command line that cannot be run (exit code 64). `message` is ready to print.
public struct CLIUsageError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum CLIParser {
    public static let help = """
    Usage: kumanda <command> [options]

    Commands:
      link [--ttl 30m|1h|8h|permanent] [--view-only] [--label <text>] [--json]
                          Create an access link and print its URL (only the URL).
      links [--json]      List active links.
      revoke <id>         Revoke one link (see `kumanda links` for ids).
      revoke --all        Revoke every link.
      status [--json]     Show permissions, Tailscale serve, links and viewers.
                          Exits 0 only when Kumanda is ready (3: a permission is
                          missing, 4: Tailscale or serve is not ready).
      setup [--port <n>] [--remove]
                          Configure `tailscale serve` for Kumanda (safe to repeat).
                          --remove undoes it for that port, only if it points at Kumanda.
      open                Open the Kumanda settings window.
      login-item [on|off] Show, or turn on/off, starting Kumanda when you log in.
      --version           Print the version.
      --help              Show this help.

    The default link lifetime is set by "defaultTTL" in ~/.config/kumanda/config.json (8h).
    Results go to stdout; messages and errors go to stderr.
    Exit codes: 0 ok, 1 failed, 2 Kumanda could not be started, 3 permission missing,
    4 Tailscale or serve not ready, 64 usage error.
    """

    private struct Options {
        var flags: Set<String> = []
        var values: [String: String] = [:]
        var positionals: [String] = []
    }

    /// Parses `arguments` (without argv[0]). An empty list is `.help`.
    public static func parse(_ arguments: [String]) -> Result<CLICommand, CLIUsageError> {
        do { return .success(try parseThrowing(arguments)) } catch let error as CLIUsageError { return .failure(error) } catch {
            return .failure(CLIUsageError("\(error)"))
        }
    }

    private static func parseThrowing(_ arguments: [String]) throws -> CLICommand {
        guard let command = arguments.first else { return .help }
        let rest = Array(arguments.dropFirst())
        if arguments.contains("--help") || arguments.contains("-h") { return .help }
        switch command {
        case "--version", "version":
            guard rest.isEmpty else { throw CLIUsageError("'\(command)' takes no arguments") }
            return .version
        case "link":
            let options = try scan(rest, command: command, flags: ["--view-only", "--json"], valued: ["--ttl", "--label"], positionals: 0)
            let ttl = try options.values["--ttl"].map { value -> LinkTTL in
                do { return try LinkTTL.parse(value) } catch { throw CLIUsageError("invalid --ttl '\(value)': use one of \(LinkTTL.allowedSpellings)") }
            }
            if let label = options.values["--label"], label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw CLIUsageError("--label must not be empty")
            }
            return .link(ttl: ttl, mode: options.flags.contains("--view-only") ? .viewOnly : .control, label: options.values["--label"], json: options.flags.contains("--json"))
        case "links":
            let options = try scan(rest, command: command, flags: ["--json"], valued: [], positionals: 0)
            return .links(json: options.flags.contains("--json"))
        case "revoke":
            let options = try scan(rest, command: command, flags: ["--all"], valued: [], positionals: 1)
            switch (options.flags.contains("--all"), options.positionals.first) {
            case (true, nil): return .revoke(.all)
            case (false, let id?):
                guard !id.isEmpty else { throw CLIUsageError("revoke needs a link id") }
                return .revoke(.id(id))
            case (true, .some): throw CLIUsageError("revoke takes either <id> or --all, not both")
            case (false, nil): throw CLIUsageError("revoke needs a link id or --all")
            }
        case "status":
            let options = try scan(rest, command: command, flags: ["--json"], valued: [], positionals: 0)
            return .status(json: options.flags.contains("--json"))
        case "setup":
            let options = try scan(rest, command: command, flags: ["--remove"], valued: ["--port"], positionals: 0)
            var port: Int?
            if let text = options.values["--port"] {
                guard let value = Int(text), (1...65535).contains(value) else {
                    throw CLIUsageError("invalid --port '\(text)': use a number from 1 to 65535")
                }
                port = value
            }
            return .setup(port: port, remove: options.flags.contains("--remove"))
        case "open":
            _ = try scan(rest, command: command, flags: [], valued: [], positionals: 0)
            return .open
        case "login-item":
            let options = try scan(rest, command: command, flags: [], valued: [], positionals: 1)
            switch options.positionals.first {
            case nil: return .loginItem(enable: nil)
            case "on": return .loginItem(enable: true)
            case "off": return .loginItem(enable: false)
            case let other?: throw CLIUsageError("login-item takes 'on' or 'off', not '\(other)'")
            }
        default:
            if command.hasPrefix("-") { throw CLIUsageError("unknown option '\(command)'") }
            throw CLIUsageError("unknown command '\(command)'")
        }
    }

    private static func scan(_ arguments: [String], command: String, flags: Set<String>, valued: Set<String>, positionals: Int) throws -> Options {
        var options = Options()
        var index = 0
        func setValue(_ name: String, _ value: String) throws {
            guard options.values[name] == nil else { throw CLIUsageError("\(name) was given more than once") }
            options.values[name] = value
        }
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument.hasPrefix("--") {
                let name: String
                var inline: String?
                if let equals = argument.firstIndex(of: "=") {
                    name = String(argument[..<equals])
                    inline = String(argument[argument.index(after: equals)...])
                } else {
                    name = argument
                }
                if flags.contains(name) {
                    guard inline == nil else { throw CLIUsageError("\(name) takes no value") }
                    guard !options.flags.contains(name) else { throw CLIUsageError("\(name) was given more than once") }
                    options.flags.insert(name)
                } else if valued.contains(name) {
                    if let inline {
                        try setValue(name, inline)
                    } else {
                        guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                            throw CLIUsageError("\(name) needs a value")
                        }
                        try setValue(name, arguments[index])
                        index += 1
                    }
                } else {
                    throw CLIUsageError("unknown option '\(name)' for '\(command)'")
                }
            } else if argument.hasPrefix("-"), argument.count > 1 {
                throw CLIUsageError("unknown option '\(argument)' for '\(command)'")
            } else {
                guard options.positionals.count < positionals else {
                    throw CLIUsageError("unexpected argument '\(argument)' for '\(command)'")
                }
                options.positionals.append(argument)
            }
        }
        return options
    }
}
