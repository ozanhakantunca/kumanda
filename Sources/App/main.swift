import AppKit

// Entry point. Top-level code in main.swift runs on the main thread.
MainActor.assumeIsolated {
    // Shell-driven end-to-end tests: control plane + streaming without the menu bar UI.
    if Array(CommandLine.arguments.dropFirst()) == ["--headless-dev"] {
        HeadlessDev.run()
    }
    // `kumanda <command> …` talks to the running app (starting it if needed) and exits.
    if let code = CLIEntry.runIfRequested(arguments: CommandLine.arguments) {
        exit(code)
    }
    AppEntry.run()
}
