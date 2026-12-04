// swift-tools-version:6.0
// Kumanda — free & open-source remote screen access for macOS over Tailscale (GPL-3.0)
import PackageDescription

let package = Package(
    name: "Kumanda",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Kumanda", targets: ["Kumanda"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", from: "2.8.1"),
    ],
    targets: [
        // Menu bar app, onboarding, link window, control plane, CLI. Bundled into Kumanda.app by scripts/build-app.sh.
        .executableTarget(
            name: "Kumanda",
            dependencies: ["KumandaCore", "KumandaSystem", "KumandaServer"],
            path: "Sources/App"
        ),
        // HTTP + WebSocket server, sessions, stream fan-out, embedded web client (Sources/Server/Web).
        // Gets video/input through KumandaCore protocols; never imports KumandaSystem.
        .target(
            name: "KumandaServer",
            dependencies: [
                "KumandaCore",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
            ],
            path: "Sources/Server",
            resources: [.copy("Web")]
        ),
        // macOS integration: ScreenCaptureKit, VideoToolbox, CGEvent, permissions, Tailscale CLI bridge.
        .target(
            name: "KumandaSystem",
            dependencies: ["KumandaCore"],
            path: "Sources/System"
        ),
        // Pure logic: links/tokens, settings, wire + control protocols, key code table, parsers. No AppKit.
        .target(
            name: "KumandaCore",
            path: "Sources/Core"
        ),
        .testTarget(name: "KumandaCoreTests", dependencies: ["KumandaCore"], path: "Tests/CoreTests"),
        .testTarget(
            name: "KumandaServerTests",
            dependencies: [
                "KumandaServer",
                "KumandaCore",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "HummingbirdWSClient", package: "hummingbird-websocket"),
                .product(name: "HummingbirdWSTesting", package: "hummingbird-websocket"),
            ],
            path: "Tests/ServerTests"
        ),
        .testTarget(name: "KumandaSystemTests", dependencies: ["KumandaSystem", "KumandaCore"], path: "Tests/SystemTests"),
        .testTarget(name: "KumandaAppTests", dependencies: ["Kumanda", "KumandaCore", "KumandaSystem"], path: "Tests/AppTests"),
    ],
    swiftLanguageModes: [.v5]
)
