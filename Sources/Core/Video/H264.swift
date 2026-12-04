import Foundation

/// Pure H.264 parameter-set helpers: SPS parsing, the WebCodecs codec string and the avcC record.
/// No VideoToolbox or CoreMedia here, so everything is unit-testable with byte samples.
public enum H264 {
    /// The fields of an SPS that Kumanda needs (ITU-T H.264 §7.3.2.1.1).
    public struct SPSInfo: Sendable, Equatable {
        public let profileIdc: UInt8
        /// constraint_set0..5_flag + reserved_zero_2bits, as one byte.
        public let constraintFlags: UInt8
        public let levelIdc: UInt8
        public let chromaFormatIdc: UInt8
        public let bitDepthLuma: UInt8
        public let bitDepthChroma: UInt8
    }

    public static let spsNALType: UInt8 = 7
    public static let ppsNALType: UInt8 = 8

    /// Profiles whose SPS carries chroma_format_idc and the bit depths (spec 7.3.2.1.1).
    private static let highProfiles: Set<UInt8> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
    /// Profiles whose avcC record carries the chroma/bit-depth extension (ISO/IEC 14496-15 §5.3.3.1.2).
    private static let avcCExtensionProfiles: Set<UInt8> = [100, 110, 122, 144]

    // MARK: SPS

    /// Parses an SPS NAL unit, including its one-byte NAL header (`0x27`/`0x67`). Nil if it is not an SPS
    /// or is too short to hold profile, constraint flags and level.
    public static func parseSPS(_ sps: Data) -> SPSInfo? {
        let bytes = [UInt8](sps)
        guard bytes.count >= 4, bytes[0] & 0x80 == 0, bytes[0] & 0x1F == spsNALType else { return nil }
        let profile = bytes[1]
        var chroma: UInt8 = 1
        var lumaDepth: UInt8 = 8
        var chromaDepth: UInt8 = 8
        if highProfiles.contains(profile) {
            // The rest is RBSP: strip emulation prevention bytes (00 00 03 -> 00 00) before bit parsing.
            var reader = BitReader(removingEmulationPrevention(bytes[4...]))
            guard reader.readUE() != nil,                       // seq_parameter_set_id
                  let chromaFormat = reader.readUE(), chromaFormat <= 3 else { return nil }
            if chromaFormat == 3 { guard reader.readBit() != nil else { return nil } } // separate_colour_plane_flag
            guard let luma = reader.readUE(), luma <= 6, let chromaBits = reader.readUE(), chromaBits <= 6 else { return nil }
            chroma = UInt8(chromaFormat)
            lumaDepth = UInt8(8 + luma)
            chromaDepth = UInt8(8 + chromaBits)
        }
        return SPSInfo(profileIdc: profile, constraintFlags: bytes[2], levelIdc: bytes[3],
                       chromaFormatIdc: chroma, bitDepthLuma: lumaDepth, bitDepthChroma: chromaDepth)
    }

    // MARK: Codec string

    /// `avc1.PPCCLL` (lowercase hex of profile_idc, constraint flags, level_idc) for an SPS NAL unit.
    public static func codecString(sps: Data) -> String? {
        guard let info = parseSPS(sps) else { return nil }
        return codecString(profile: info.profileIdc, constraints: info.constraintFlags, level: info.levelIdc)
    }

    /// The codec string from an avcC record: bytes 1...3 are copied verbatim from the SPS.
    public static func codecString(avcC: Data) -> String? {
        let bytes = [UInt8](avcC.prefix(4))
        guard bytes.count == 4, bytes[0] == 1 else { return nil }
        return codecString(profile: bytes[1], constraints: bytes[2], level: bytes[3])
    }

    private static func codecString(profile: UInt8, constraints: UInt8, level: UInt8) -> String {
        "avc1." + [profile, constraints, level].map { hex2($0) }.joined()
    }

    private static func hex2(_ byte: UInt8) -> String {
        let digits = Array("0123456789abcdef")
        return String([digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
    }

    // MARK: avcC

    /// Builds an `AVCDecoderConfigurationRecord` (WebCodecs `VideoDecoderConfig.description`) from SPS and
    /// PPS NAL units (each with its NAL header). For High-family profiles the chroma/bit-depth extension is
    /// appended, which is the byte layout VideoToolbox produces too. Nil for malformed input.
    public static func makeAVCC(sps: [Data], pps: [Data], nalLengthSize: Int = 4) -> Data? {
        guard (1...4).contains(nalLengthSize),
              (1...31).contains(sps.count), (1...255).contains(pps.count),
              sps.allSatisfy({ $0.count <= Int(UInt16.max) && $0.first.map { $0 & 0x80 == 0 && $0 & 0x1F == spsNALType } == true }),
              pps.allSatisfy({ !$0.isEmpty && $0.count <= Int(UInt16.max) && $0.first.map { $0 & 0x80 == 0 && $0 & 0x1F == ppsNALType } == true }),
              let info = parseSPS(sps[0])
        else { return nil }

        var record = Data()
        record.append(1)                                    // configurationVersion
        record.append(info.profileIdc)
        record.append(info.constraintFlags)
        record.append(info.levelIdc)
        record.append(0xFC | UInt8(nalLengthSize - 1))      // reserved(6) | lengthSizeMinusOne
        record.append(0xE0 | UInt8(sps.count))              // reserved(3) | numOfSequenceParameterSets
        for unit in sps { appendBE16(&record, unit.count); record.append(unit) }
        record.append(UInt8(pps.count))
        for unit in pps { appendBE16(&record, unit.count); record.append(unit) }
        if avcCExtensionProfiles.contains(info.profileIdc) {
            record.append(0xFC | info.chromaFormatIdc)
            record.append(0xF8 | (info.bitDepthLuma - 8))
            record.append(0xF8 | (info.bitDepthChroma - 8))
            record.append(0)                                // numOfSequenceParameterSetExt
        }
        return record
    }

    /// Single SPS + single PPS convenience.
    public static func makeAVCC(sps: Data, pps: Data, nalLengthSize: Int = 4) -> Data? {
        makeAVCC(sps: [sps], pps: [pps], nalLengthSize: nalLengthSize)
    }

    /// The parameter sets and NAL length size stored in an avcC record. Nil if it is truncated or has a
    /// wrong version.
    public struct ConfigurationRecord: Sendable, Equatable {
        public let sps: [Data]
        public let pps: [Data]
        public let nalLengthSize: Int
    }

    public static func parseAVCC(_ avcC: Data) -> ConfigurationRecord? {
        let bytes = [UInt8](avcC)
        guard bytes.count >= 7, bytes[0] == 1 else { return nil }
        let lengthSize = Int(bytes[4] & 0x03) + 1
        var offset = 5
        func readSets(count: Int) -> [Data]? {
            var sets: [Data] = []
            for _ in 0..<count {
                guard offset + 2 <= bytes.count else { return nil }
                let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                offset += 2
                guard offset + length <= bytes.count else { return nil }
                sets.append(Data(bytes[offset..<offset + length]))
                offset += length
            }
            return sets
        }
        let spsCount = Int(bytes[offset] & 0x1F)
        offset += 1
        guard let sps = readSets(count: spsCount) else { return nil }
        guard offset < bytes.count else { return nil }
        let ppsCount = Int(bytes[offset])
        offset += 1
        guard let pps = readSets(count: ppsCount) else { return nil }
        return ConfigurationRecord(sps: sps, pps: pps, nalLengthSize: lengthSize)
    }

    // MARK: Internals

    private static func appendBE16(_ data: inout Data, _ value: Int) {
        data.append(UInt8(value >> 8 & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    static func removingEmulationPrevention(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var zeros = 0
        for byte in bytes {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }
}

/// MSB-first bit reader with Exp-Golomb support.
struct BitReader {
    private let bytes: [UInt8]
    private var position = 0 // in bits

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func readBit() -> UInt32? {
        guard position < bytes.count * 8 else { return nil }
        let bit = bytes[position >> 3] >> (7 - UInt8(position & 7)) & 1
        position += 1
        return UInt32(bit)
    }

    /// Unsigned Exp-Golomb, `ue(v)`. Nil when the data ends or the code is longer than 32 bits.
    mutating func readUE() -> UInt32? {
        var leadingZeros = 0
        while true {
            guard let bit = readBit() else { return nil }
            if bit == 1 { break }
            leadingZeros += 1
            if leadingZeros > 31 { return nil }
        }
        var value: UInt32 = 0
        for _ in 0..<leadingZeros {
            guard let bit = readBit() else { return nil }
            value = value << 1 | bit
        }
        return (UInt32(1) << UInt32(leadingZeros)) - 1 + value
    }
}
