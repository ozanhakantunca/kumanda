import CryptoKit
import Foundation
import Logging
import Security

/// A value behind a lock. Used where state is touched from NIO tasks and the video source's queue,
/// so the hot path never hops through an actor.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

enum SecureRandom {
    /// 128 random bits as 22 base64url characters (no padding).
    static func id() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // SystemRandomNumberGenerator is also a CSPRNG on Darwin.
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices { bytes[i] = UInt8.random(in: .min ... .max, using: &rng) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Hash used as the session table key, so the table never holds a usable cookie value.
    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum WallClock {
    /// Wall clock, µs since the Unix epoch (same clock the client compares `captureMicros` against).
    static func wallMicros() -> UInt64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return UInt64(tv.tv_sec) * 1_000_000 + UInt64(tv.tv_usec)
    }
}

enum Loopback {
    /// true for 127.0.0.0/8, ::1 and "localhost".
    static func isLoopbackHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h == "::1" || h == "[::1]" { return true }
        var addr = in_addr()
        if inet_pton(AF_INET, h, &addr) == 1 {
            return UInt32(bigEndian: addr.s_addr) >> 24 == 127
        }
        return false
    }

    /// The host part of a `Host` header value (`name:port`, `[v6]:port`).
    static func hostName(fromAuthority authority: String) -> String {
        if authority.hasPrefix("[") {
            if let end = authority.firstIndex(of: "]") { return String(authority[...end]) }
            return authority
        }
        if let colon = authority.lastIndex(of: ":") { return String(authority[..<colon]) }
        return authority
    }
}

extension Logger {
    static func kumandaServer() -> Logger {
        var logger = Logger(label: "io.github.ozanhakantunca.kumanda.server")
        logger.logLevel = .info
        return logger
    }
}
