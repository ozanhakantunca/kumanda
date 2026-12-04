import Foundation
import os

/// `os.Logger` instances for the data plane. Same subsystem as the app, so one `log stream` predicate
/// shows everything. Nothing here may log typed text, key codes of character keys or pixel data.
enum DataPlaneLog {
    static let subsystem = Bundle.main.bundleIdentifier ?? "io.github.ozanhakantunca.kumanda"

    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let encoder = Logger(subsystem: subsystem, category: "encoder")
    static let input = Logger(subsystem: subsystem, category: "input")
}

/// Wall clock in microseconds since the Unix epoch (what `EncodedFrame.captureMicros` carries).
func wallClockMicros() -> UInt64 {
    var tv = timeval()
    gettimeofday(&tv, nil)
    return UInt64(tv.tv_sec) * 1_000_000 + UInt64(tv.tv_usec)
}

private let machTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

/// Converts a `mach_absolute_time` value (ScreenCaptureKit's `displayTime`) to wall clock microseconds.
func machTimeToWallMicros(_ machTime: UInt64) -> UInt64 {
    let now = mach_absolute_time()
    let wall = wallClockMicros()
    guard machTime < now else { return wall }
    let deltaNanos = (now - machTime) * UInt64(machTimebase.numer) / UInt64(machTimebase.denom)
    return wall &- deltaNanos / 1000
}
