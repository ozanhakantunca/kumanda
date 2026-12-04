import Foundation

/// Helpers for AVCC access units: NAL units prefixed with big-endian length fields (normally 4 bytes).
public enum AVCC {
    /// One NAL unit inside an access unit. `offset`/`length` address the NAL unit (header included,
    /// length field excluded) relative to the start of the data that was scanned.
    public struct NALUnit: Sendable, Equatable {
        public let type: UInt8
        public let refIdc: UInt8
        public let offset: Int
        public let length: Int
    }

    /// Splits an access unit into NAL units. Returns nil if the data is not a well-formed AVCC stream:
    /// a truncated length field, a zero length, a NAL unit running past the end, a set forbidden_zero_bit
    /// or no NAL unit at all.
    public static func nalUnits(in data: Data, lengthSize: Int = 4) -> [NALUnit]? {
        guard (1...4).contains(lengthSize), !data.isEmpty else { return nil }
        let result: [NALUnit]? = data.withUnsafeBytes { raw -> [NALUnit]? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var units: [NALUnit] = []
            var offset = 0
            while offset < bytes.count {
                guard offset + lengthSize <= bytes.count else { return nil }
                var length = 0
                for i in 0..<lengthSize { length = length << 8 | Int(bytes[offset + i]) }
                offset += lengthSize
                guard length > 0, offset + length <= bytes.count else { return nil }
                let header = bytes[offset]
                guard header & 0x80 == 0 else { return nil }
                units.append(NALUnit(type: header & 0x1F, refIdc: header >> 5 & 0x03, offset: offset, length: length))
                offset += length
            }
            return units
        }
        guard let units = result, !units.isEmpty else { return nil }
        return units
    }

    /// True for a well-formed AVCC access unit.
    public static func isValid(_ data: Data, lengthSize: Int = 4) -> Bool {
        nalUnits(in: data, lengthSize: lengthSize) != nil
    }

    /// True if the access unit holds an IDR slice (NAL type 5). Malformed data is not a keyframe.
    public static func isKeyframe(_ data: Data, lengthSize: Int = 4) -> Bool {
        nalUnits(in: data, lengthSize: lengthSize)?.contains { $0.type == 5 } ?? false
    }
}
