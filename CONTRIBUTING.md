# Contributing

Install macOS 14 or later and the Command Line Tools (`xcode-select --install`, Swift 6.2 or later), then clone the repository. Build and test with:

```sh
swift build
swift test
scripts/build-app.sh --arch native
```

When working in parallel, use a separate scratch directory to avoid build locks, for example `swift build --scratch-path .build-yourname` and `swift test --scratch-path .build-yourname` (`KUMANDA_SCRATCH_PATH=.build-yourname scripts/build-app.sh` for the app bundle).

Code layout: `Sources/Core` is pure logic (links, tokens, settings, protocols; Foundation only, no AppKit), `Sources/System` the macOS integration (screen capture, input injection, permissions, the Tailscale bridge), `Sources/Server` the HTTP and WebSocket server with the embedded web client, and `Sources/App` the menu bar app, control plane and CLI. Keep logic testable in `Core`; tests use Swift Testing (`import Testing`).

How the parts fit together, the security model and the wire protocol are described in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md); change that document together with the code. Never put real hostnames, IP addresses, device names or emails into the repository; use `example-mac.tail0000.ts.net`, `100.64.0.1` and `user@example.com`.

Write clear, idiomatic Swift. Mark UI code `@MainActor`. Every user-visible string needs an English and a Turkish translation.

Open an issue to discuss substantial changes, then submit a pull request describing the change and its tests. Keep changes focused and address review feedback. Contributions are accepted under GPL-3.0-only: inbound licensing matches the project's outbound license.
