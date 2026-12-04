import Foundation
import Testing
@testable import KumandaCore

@Suite struct AVCCNALTests {
    private func accessUnit(_ nals: [[UInt8]], lengthSize: Int = 4) -> Data {
        var data = Data()
        for nal in nals {
            for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) { data.append(UInt8(nal.count >> shift & 0xFF)) }
            data.append(contentsOf: nal)
        }
        return data
    }

    @Test func iteratesNALUnits() throws {
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x10]
        let sei: [UInt8] = [0x06, 0x05, 0x01]
        let data = accessUnit([sei, idr])
        let units = try #require(AVCC.nalUnits(in: data))
        #expect(units == [
            AVCC.NALUnit(type: 6, refIdc: 0, offset: 4, length: 3),
            AVCC.NALUnit(type: 5, refIdc: 3, offset: 11, length: 5),
        ])
        #expect(AVCC.isKeyframe(data))
        #expect(AVCC.isValid(data))
    }

    @Test func nonKeyframe() {
        let data = accessUnit([[0x41, 0x9A, 0x24, 0x6C]]) // non-IDR slice, ref_idc 2
        #expect(AVCC.isValid(data))
        #expect(!AVCC.isKeyframe(data))
    }

    @Test func otherLengthSizes() throws {
        let data = accessUnit([[0x65, 1, 2, 3]], lengthSize: 2)
        #expect(AVCC.nalUnits(in: data, lengthSize: 2)?.count == 1)
        #expect(AVCC.isKeyframe(data, lengthSize: 2))
        #expect(!AVCC.isValid(data, lengthSize: 4))
    }

    @Test func rejectsMalformedData() {
        #expect(AVCC.nalUnits(in: Data()) == nil)
        #expect(AVCC.nalUnits(in: Data([0, 0, 0])) == nil)                          // truncated length field
        #expect(AVCC.nalUnits(in: Data([0, 0, 0, 0])) == nil)                       // zero length
        #expect(AVCC.nalUnits(in: Data([0, 0, 0, 9, 0x65, 1])) == nil)              // runs past the end
        #expect(AVCC.nalUnits(in: Data([0, 0, 0, 1, 0xE5])) == nil)                 // forbidden_zero_bit
        #expect(AVCC.nalUnits(in: accessUnit([[0x65, 1]]) + Data([0, 0])) == nil)   // trailing garbage
        #expect(AVCC.nalUnits(in: Data([0, 0, 1, 0x65, 1, 2]), lengthSize: 4) == nil) // Annex B is not AVCC
        #expect(AVCC.nalUnits(in: Data([1]), lengthSize: 0) == nil)
        #expect(!AVCC.isKeyframe(Data([0, 0, 0, 9, 0x65])))
    }

    @Test func worksOnDataSlices() throws {
        let full = Data([0xFF, 0xFF]) + accessUnit([[0x65, 9, 9]])
        let slice = full.dropFirst(2) // startIndex == 2
        #expect(AVCC.isKeyframe(slice))
        #expect(try #require(AVCC.nalUnits(in: slice)).first?.offset == 4)
    }
}
