import Testing
@testable import KumandaCore

@Test func ttlRawValuesMatchCLISpellings() {
    #expect(LinkTTL.allCases.map(\.rawValue) == ["30m", "1h", "8h", "permanent"])
    #expect(LinkTTL.permanent.duration == nil)
}
