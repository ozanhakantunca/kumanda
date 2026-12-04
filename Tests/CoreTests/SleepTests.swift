import Testing
@testable import KumandaCore

struct SleepTests {
    @Test func durationToNanoseconds() {
        #expect(Duration.seconds(2).kumandaNanoseconds == 2_000_000_000)
        #expect(Duration.milliseconds(250).kumandaNanoseconds == 250_000_000)
        #expect(Duration.nanoseconds(7).kumandaNanoseconds == 7)
        #expect(Duration.seconds(-1).kumandaNanoseconds == 0)
        #expect(Duration.seconds(Int64.max).kumandaNanoseconds == .max)
    }

    @Test func sleepIsCancellable() async {
        let task = Task { try await kumandaSleep(.seconds(30)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
