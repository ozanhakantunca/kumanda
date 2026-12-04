import Foundation
import KumandaCore

/// Where CLI output goes. Results on stdout, everything else on stderr.
struct CLIConsole {
    var out: (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
    var err: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
}

/// CLI dispatch. `kumanda <command>` talks to the running app (starting it if needed) and exits.
enum CLIEntry {
    enum Dispatch: Equatable {
        case startApp
        case command(CLICommand)
        case usageError(CLIUsageError)
    }

    /// Returns an exit code when `arguments` ask for a CLI command; nil to start the menu bar app.
    /// `arguments` includes argv[0], like `CommandLine.arguments`.
    @MainActor static func runIfRequested(arguments: [String]) -> Int32? {
        let client = CLIClient(autoStart: !CLISocket.isOverridden())
        return run(arguments: arguments, parentProcessID: getppid(), client: client, console: CLIConsole())
    }

    /// Dispatch rules:
    /// - no arguments and the parent is launchd (started by LaunchServices), or only `--run-app`: start the app;
    /// - no arguments from a terminal or an agent: print help (never start the GUI inside an agent's process);
    /// - anything else is a command.
    static func dispatch(arguments: [String], parentProcessID: pid_t) -> Dispatch {
        let args = Array(arguments.dropFirst())
        if args == ["--run-app"] { return .startApp }
        if args.isEmpty { return parentProcessID == 1 ? .startApp : .command(.help) }
        // Old LaunchServices versions pass a process serial number argument.
        if parentProcessID == 1, args.allSatisfy({ $0.hasPrefix("-psn_") }) { return .startApp }
        switch CLIParser.parse(args) {
        case .success(let command): return .command(command)
        case .failure(let error): return .usageError(error)
        }
    }

    static func run(arguments: [String], parentProcessID: pid_t, client: CLIClient, console: CLIConsole) -> Int32? {
        switch dispatch(arguments: arguments, parentProcessID: parentProcessID) {
        case .startApp:
            return nil
        case .usageError(let error):
            console.err("kumanda: \(error.message)")
            console.err("Try 'kumanda --help'.")
            return 64
        case .command(let command):
            return execute(command, client: client, console: console)
        }
    }

    static func execute(_ command: CLICommand, client: CLIClient, console: CLIConsole) -> Int32 {
        switch command {
        case .help:
            console.out(CLIParser.help)
            return 0
        case .version:
            console.out("Kumanda \(AppVersion.current())")
            return 0
        case .link(let ttl, let mode, let label, let json):
            return perform(ControlRequest(command: .link, ttl: ttl, mode: mode, label: label), client: client, console: console) { response in
                guard let link = response.link, link.url != nil else { return invalid(console) }
                console.out(CLIRender.link(link, json: json))
                return 0
            }
        case .links(let json):
            return perform(ControlRequest(command: .links), client: client, console: console) { response in
                guard let links = response.links else { return invalid(console) }
                let text = CLIRender.links(links, json: json)
                if text.isEmpty { console.err("No active links.") } else { console.out(text) }
                return 0
            }
        case .revoke(let target):
            let request: ControlRequest
            switch target {
            case .all: request = ControlRequest(command: .revoke, all: true)
            case .id(let id): request = ControlRequest(command: .revoke, id: id)
            }
            return perform(request, client: client, console: console) { response in
                if let message = response.message { console.err(message) }
                return 0
            }
        case .status(let json):
            return perform(ControlRequest(command: .status), client: client, console: console) { response in
                guard let report = response.status else { return invalid(console) }
                console.out(CLIRender.status(report, json: json))
                let code = CLIRender.statusExitCode(report)
                if report.tailscale.serve != .ready {
                    console.err("kumanda: \(report.tailscale.detail ?? "Tailscale is not ready. Run `kumanda setup`.")")
                } else if !report.missingPermissions.isEmpty {
                    console.err("kumanda: Missing permission: \(report.missingPermissions.joined(separator: ", ")). Allow Kumanda in System Settings > Privacy & Security.")
                }
                return code
            }
        case .setup(let port, let remove):
            return perform(ControlRequest(command: .setup, port: port, remove: remove ? true : nil), client: client, console: console, responseTimeout: 90) { response in
                if let message = response.message { console.err(message) }
                return 0
            }
        case .open:
            return perform(ControlRequest(command: .open), client: client, console: console) { _ in 0 }
        case .loginItem(let enable):
            return perform(ControlRequest(command: .loginItem, enable: enable), client: client, console: console) { response in
                if let message = response.message { console.out(message) }
                return 0
            }
        }
    }

    private static func invalid(_ console: CLIConsole) -> Int32 {
        console.err("kumanda: The running Kumanda sent an incomplete answer. A different Kumanda build may be running; quit it and try again.")
        return 1
    }

    private static func perform(
        _ request: ControlRequest, client: CLIClient, console: CLIConsole, responseTimeout: TimeInterval = 30,
        onSuccess: (ControlResponse) -> Int32
    ) -> Int32 {
        switch client.send(request, responseTimeout: responseTimeout) {
        case .failure(let error):
            console.err("kumanda: \(error.message)")
            return error.exitCode
        case .success(let response):
            if !response.ok {
                let failure = response.error ?? ControlFailure(kind: .failure, message: "Kumanda could not perform the command.")
                console.err("kumanda: \(failure.message)")
                if failure.kind == .usage { console.err("Try 'kumanda --help'.") }
                return CLIRender.exitCode(for: failure.kind)
            }
            return onSuccess(response)
        }
    }
}
