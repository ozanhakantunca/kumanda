/// Sleeps for `duration` (cancellable, throws `CancellationError`).
///
/// Use this instead of `Task.sleep(for:)`: in optimized builds the generic, clock-specialized
/// `Task.sleep(for:tolerance:clock:)` aborted inside `swift_task_dealloc` a few seconds after launch
/// (every release build of 0.1.0, debug builds were fine). `Task.sleep(nanoseconds:)` is not generic.
public func kumandaSleep(_ duration: Duration) async throws {
    try await Task.sleep(nanoseconds: duration.kumandaNanoseconds)
}

extension Duration {
    /// Whole nanoseconds, clamped to `0...UInt64.max`.
    public var kumandaNanoseconds: UInt64 {
        let (seconds, attoseconds) = components
        guard seconds >= 0 else { return 0 }
        let (whole, overflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if overflow { return .max }
        let (total, overflow2) = whole.addingReportingOverflow(UInt64(max(0, attoseconds) / 1_000_000_000))
        return overflow2 ? .max : total
    }
}
