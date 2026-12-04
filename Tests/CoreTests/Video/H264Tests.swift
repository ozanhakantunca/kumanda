import Foundation
import Testing
@testable import KumandaCore

/// Byte samples are SPS/PPS NAL units captured from the VideoToolbox hardware encoder (Apple silicon,
/// low-latency rate control), together with the avcC record VideoToolbox built for them.
enum H264Samples {
    static func bytes(_ hex: String) -> Data {
        Data(hex.split(separator: " ").map { UInt8($0, radix: 16)! })
    }

    // 2560x1440 High, level 5.0
    static let sps2560 = bytes("27 64 00 32 AC 13 14 20 02 80 0B 5A 6A 04 04 04 0F 08 04 22 20")
    static let pps2560 = bytes("28 EE 3C B0")
    static let avcC2560 = bytes("01 64 00 32 FF E1 00 15 27 64 00 32 AC 13 14 20 02 80 0B 5A 6A 04 04 04 0F 08 04 22 20 01 00 04 28 EE 3C B0 FD F8 F8 00")
    // 1600x900 High, level 4.0
    static let sps1600 = bytes("27 64 00 28 AC 13 14 60 19 01 CF E7 9A 81 01 01 03 C2 01 09 A0")
    static let pps1600 = bytes("28 EE 3C B0")
    static let avcC1600 = bytes("01 64 00 28 FF E1 00 15 27 64 00 28 AC 13 14 60 19 01 CF E7 9A 81 01 01 03 C2 01 09 A0 01 00 04 28 EE 3C B0 FD F8 F8 00")
    // 3840x2160 High, level 5.1
    static let sps3840 = bytes("27 64 00 33 AC 13 14 60 0F 00 10 FA 6A 04 04 04 0F 08 04 26 80")
    // 1920x1080 Main, level 4.0
    static let spsMain = bytes("27 4D 00 28 89 8A 28 0F 00 44 FC B3 50 20 20 20 78 40 21 2C")
    static let ppsMain = bytes("28 EE 3C 80")
    static let avcCMain = bytes("01 4D 00 28 FF E1 00 14 27 4D 00 28 89 8A 28 0F 00 44 FC B3 50 20 20 20 78 40 21 2C 01 00 04 28 EE 3C 80")
    // 640x480 Baseline, level 3.0
    static let spsBaseline = bytes("27 42 00 1E 89 8A 38 14 07 B4 D4 08 08 08 1E 10 08 4F")
    static let ppsBaseline = bytes("28 CE 3C 80")
    // 640x480 High, level 3.0 (software encoder)
    static let spsHigh30 = bytes("27 64 00 1E AC 56 80 A0 3D 90")
    // x264, 1920x1080 High 4.0, with `67` NAL header and an emulation prevention byte (00 00 03) inside.
    static let spsX264 = bytes("67 64 00 28 AC D9 40 78 02 27 E5 C0 44 00 00 03 00 04 00 00 03 00 F0 3C 60 C6 58")
}

@Suite struct H264CodecStringTests {
    @Test func highProfileLevels() {
        #expect(H264.codecString(sps: H264Samples.sps1600) == "avc1.640028")   // High 4.0
        #expect(H264.codecString(sps: H264Samples.sps2560) == "avc1.640032")   // High 5.0
        #expect(H264.codecString(sps: H264Samples.sps3840) == "avc1.640033")   // High 5.1
        #expect(H264.codecString(sps: H264Samples.spsHigh30) == "avc1.64001e") // High 3.0
        #expect(H264.codecString(sps: H264Samples.spsX264) == "avc1.640028")
    }

    @Test func mainAndBaseline() {
        #expect(H264.codecString(sps: H264Samples.spsMain) == "avc1.4d0028")
        #expect(H264.codecString(sps: H264Samples.spsBaseline) == "avc1.42001e")
    }

    @Test func constraintFlagsAreCopiedVerbatim() {
        // Constrained Baseline 3.0 (constraint_set1) and Constrained High 4.2 (constraint_set4+5).
        #expect(H264.codecString(sps: Data([0x67, 0x42, 0xC0, 0x1E, 0xDA])) == "avc1.42c01e")
        #expect(H264.codecString(sps: Data([0x67, 0x64, 0x0C, 0x2A, 0xAC, 0xD9])) == "avc1.640c2a")
    }

    @Test func codecStringFromAVCCMatchesSPS() {
        #expect(H264.codecString(avcC: H264Samples.avcC2560) == "avc1.640032")
        #expect(H264.codecString(avcC: H264Samples.avcC1600) == "avc1.640028")
        #expect(H264.codecString(avcC: H264Samples.avcCMain) == "avc1.4d0028")
    }

    @Test func malformedInput() {
        #expect(H264.codecString(sps: Data()) == nil)
        #expect(H264.codecString(sps: Data([0x67, 0x64, 0x00])) == nil)                // too short
        #expect(H264.codecString(sps: Data([0x68, 0x64, 0x00, 0x28])) == nil)          // PPS, not SPS
        #expect(H264.codecString(sps: Data([0xE7, 0x64, 0x00, 0x28])) == nil)          // forbidden_zero_bit
        #expect(H264.codecString(sps: Data([0x67, 0x64, 0x00, 0x28])) == nil)          // High profile, no chroma fields
        #expect(H264.codecString(avcC: Data()) == nil)
        #expect(H264.codecString(avcC: Data([1, 0x64, 0x00])) == nil)
        #expect(H264.codecString(avcC: Data([2, 0x64, 0x00, 0x28])) == nil)            // wrong version
    }

    @Test func spsInfoForHighAndBaseline() {
        let high = H264.parseSPS(H264Samples.sps2560)
        #expect(high == H264.SPSInfo(profileIdc: 100, constraintFlags: 0, levelIdc: 50, chromaFormatIdc: 1, bitDepthLuma: 8, bitDepthChroma: 8))
        let x264 = H264.parseSPS(H264Samples.spsX264)
        #expect(x264?.chromaFormatIdc == 1)
        #expect(x264?.bitDepthLuma == 8)
        let baseline = H264.parseSPS(H264Samples.spsBaseline)
        #expect(baseline?.profileIdc == 66)
        #expect(baseline?.chromaFormatIdc == 1)
    }

    @Test func tenBitHighProfileIsParsed() {
        // High 10: profile 110, sps_id=0 ('1'), chroma_format_idc=1 ('010'), luma_minus8=2 ('011'), chroma_minus8=2 ('011')
        // bits: 1 010 011 011 -> 1010 0110 11xx xxxx = A6 C0
        let sps = Data([0x67, 110, 0x00, 0x28, 0xA6, 0xC0])
        let info = H264.parseSPS(sps)
        #expect(info?.chromaFormatIdc == 1)
        #expect(info?.bitDepthLuma == 10)
        #expect(info?.bitDepthChroma == 10)
    }
}

@Suite struct H264AVCCRecordTests {
    @Test func buildsExactlyWhatVideoToolboxBuilds() {
        #expect(H264.makeAVCC(sps: H264Samples.sps2560, pps: H264Samples.pps2560) == H264Samples.avcC2560)
        #expect(H264.makeAVCC(sps: H264Samples.sps1600, pps: H264Samples.pps1600) == H264Samples.avcC1600)
        // Main profile has no extension bytes.
        #expect(H264.makeAVCC(sps: H264Samples.spsMain, pps: H264Samples.ppsMain) == H264Samples.avcCMain)
    }

    @Test func layout() throws {
        let record = try #require(H264.makeAVCC(sps: H264Samples.sps2560, pps: H264Samples.pps2560))
        #expect(record[0] == 1)                                  // version
        #expect(Array(record[1...3]) == [0x64, 0x00, 0x32])      // profile, constraints, level
        #expect(record[4] == 0xFF)                               // 4-byte NAL lengths
        #expect(record[5] == 0xE1)                               // one SPS
        #expect(Int(record[6]) << 8 | Int(record[7]) == H264Samples.sps2560.count)
        #expect(record.suffix(4) == Data([0xFD, 0xF8, 0xF8, 0x00])) // High extension: 4:2:0, 8-bit
    }

    @Test func nalLengthSizeIsEncoded() throws {
        let two = try #require(H264.makeAVCC(sps: H264Samples.spsMain, pps: H264Samples.ppsMain, nalLengthSize: 2))
        #expect(two[4] == 0xFD)
        #expect(H264.parseAVCC(two)?.nalLengthSize == 2)
    }

    @Test func roundTrip() throws {
        let record = try #require(H264.makeAVCC(sps: [H264Samples.sps1600, H264Samples.sps2560], pps: [H264Samples.pps1600]))
        let parsed = try #require(H264.parseAVCC(record))
        #expect(parsed.sps == [H264Samples.sps1600, H264Samples.sps2560])
        #expect(parsed.pps == [H264Samples.pps1600])
        #expect(parsed.nalLengthSize == 4)
        // The parsed record of a VideoToolbox avcC yields the same parameter sets.
        let vt = try #require(H264.parseAVCC(H264Samples.avcC2560))
        #expect(vt.sps == [H264Samples.sps2560])
        #expect(vt.pps == [H264Samples.pps2560])
    }

    @Test func rejectsMalformedInput() {
        #expect(H264.makeAVCC(sps: [], pps: [H264Samples.pps2560]) == nil)
        #expect(H264.makeAVCC(sps: [H264Samples.sps2560], pps: []) == nil)
        #expect(H264.makeAVCC(sps: Data(), pps: H264Samples.pps2560) == nil)
        #expect(H264.makeAVCC(sps: Data([0x67, 0x64]), pps: H264Samples.pps2560) == nil)       // truncated SPS
        #expect(H264.makeAVCC(sps: H264Samples.pps2560, pps: H264Samples.pps2560) == nil)       // PPS passed as SPS
        #expect(H264.makeAVCC(sps: H264Samples.sps2560, pps: H264Samples.sps2560) == nil)       // SPS passed as PPS
        #expect(H264.makeAVCC(sps: H264Samples.sps2560, pps: Data()) == nil)
        #expect(H264.makeAVCC(sps: H264Samples.sps2560, pps: H264Samples.pps2560, nalLengthSize: 0) == nil)
        #expect(H264.makeAVCC(sps: H264Samples.sps2560, pps: H264Samples.pps2560, nalLengthSize: 5) == nil)
        #expect(H264.makeAVCC(sps: Data(repeating: 0x67, count: 70_000), pps: H264Samples.pps2560) == nil)
    }

    @Test func parseRejectsTruncatedRecords() {
        #expect(H264.parseAVCC(Data()) == nil)
        #expect(H264.parseAVCC(Data([1, 0x64, 0, 0x32, 0xFF, 0xE1])) == nil)
        #expect(H264.parseAVCC(Data(H264Samples.avcC2560.prefix(20))) == nil)             // cut inside the SPS
        #expect(H264.parseAVCC(Data(H264Samples.avcC2560.prefix(27))) == nil)             // cut before the PPS count
        var wrongVersion = H264Samples.avcC2560
        wrongVersion[0] = 2
        #expect(H264.parseAVCC(wrongVersion) == nil)
    }
}
