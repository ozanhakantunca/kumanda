import AppKit
import KumandaCore

/// `Kumanda --headless-dev`: runs the control plane, the streaming server and capture without any menu
/// bar UI, so end-to-end tests can drive it from a shell. Security is unchanged: loopback only, link
/// tokens and the Tailscale identity check still apply. Not for normal use.
enum HeadlessDev {
    @MainActor static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let controlPlane = ControlPlane()
        controlPlane.start()
        FileHandle.standardError.write(Data("kumanda: headless-dev running (Ctrl-C or SIGTERM to stop)\n".utf8))
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                Task { @MainActor in
                    await controlPlane.shutdown()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
        app.run()
        exit(0)
    }

    @MainActor private static var signalSources: [DispatchSourceSignal] = []
}
