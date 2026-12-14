import Foundation
import Testing
@testable import MetadataKit

/// Deterministic mutation fuzzing of the legacy Office parsers (CompoundFile, PropertySet, OLE, MSDoc).
///
/// Every mutated file must either parse or throw; a Swift trap or a runaway allocation fails the run.
/// The defaults keep the suite fast. To dig deeper, set `METADATA_FUZZ_ITERATIONS` and
/// `METADATA_FUZZ_SEED`, for example:
///
///     METADATA_FUZZ_ITERATIONS=200000 METADATA_FUZZ_SEED=7 \
///       swift test --package-path Packages/MetadataKit --filter OLEFuzzTests
///
/// A failing input can be replayed by running with the same seed; the iteration number and the
/// fixture are in the failure message.
@Suite struct OLEFuzzTests {
    private static let fixtures = ["Plain.doc", "FlashPix.ppt", "Embedded.doc"]
    /// The fixtures all use 512-byte sectors; the crafted files add a 4096-byte-sector (version 4) seed.
    private static let seeds: [(name: String, bytes: [UInt8])] = [
        ("crafted v3", CraftedCompoundFile().bytes), ("crafted v4", CraftedCompoundFile(shift: 12).bytes),
    ]
    private static let defaultIterations = 3000
    private static let defaultSeed: UInt64 = 0x4D65_7461_6461_7461
    /// Wall-clock limit for the default run.
    private static let budget: TimeInterval = 30
    /// Values that steer the parsers into edge cases: special sector markers, tiny and huge
    /// counts, sizes around the mini-stream cutoff, and the sign bit of 32- and 64-bit fields.
    private static let interesting: [Int] = [
        0, 1, 2, 3, 4, 7, 8, 63, 64, 127, 128, 511, 512, 4095, 4096, 4097, 0xFFFF,
        0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFA, 0xFFFF_FFFB, 0xFFFF_FFFC, 0xFFFF_FFFD, 0xFFFF_FFFE, 0xFFFF_FFFF,
    ]

    /// SplitMix64: tiny, fast and identical on every platform, so a seed always replays the same inputs.
    private struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
    }

    private static func setting(_ name: String) -> UInt64? {
        ProcessInfo.processInfo.environment[name].flatMap { UInt64($0) }
    }

    /// Mutates `bytes`, favouring the header, the allocation tables and the directory, where a
    /// single field decides how much the parser reads.
    private static func mutate(_ bytes: inout [UInt8], _ random: inout Random) {
        let sectorSize = bytes.u16(0x1E) == 12 ? 4096 : 512
        func position() -> Int {
            switch random.below(4) {
            case 0:
                return random.below(min(bytes.count, 512))
            case 1:
                // Somewhere in a FAT, miniFAT or directory sector named by the header.
                let sector = [bytes.u32(0x4C), bytes.u32(0x30), bytes.u32(0x3C)][random.below(3)]
                let start = (sector + 1) * sectorSize
                return start < bytes.count ? start + random.below(min(sectorSize, bytes.count - start)) : random.below(bytes.count)
            default:
                return random.below(bytes.count)
            }
        }
        for _ in 0..<(1 + random.below(6)) {
            guard bytes.count > 8 else { return }
            switch random.below(10) {
            case 0...3:
                let o = position() & ~3
                if o + 4 <= bytes.count { bytes.put32(interesting[random.below(interesting.count)], at: o) }
            case 4:
                let o = position() & ~3
                if o + 8 <= bytes.count { bytes.put64(random.next() | (random.below(2) == 0 ? 1 << 63 : 0), at: o) }
            case 5:
                let o = position()
                if o + 4 <= bytes.count { bytes.put32(random.below(bytes.count / sectorSize + 4), at: o & ~3) }
            case 6:
                bytes = Array(bytes.prefix(512 + random.below(max(1, bytes.count - 512))))
            default:
                let o = position()
                if o < bytes.count { bytes[o] = UInt8(truncatingIfNeeded: random.next()) }
            }
        }
    }

    /// Everything the app and CLI do with a legacy Office file: read the properties, the MS-DOC
    /// extras and every stream, then save an edit. Returns whether the properties could be read.
    private static func exercise(_ bytes: [UInt8]) -> Bool {
        let readable = (try? OLE.read(bytes)) != nil
        if let file = try? CompoundFile(bytes: bytes) {
            _ = MSDoc.read(file)
            for (_, stream) in (try? file.allStreams()) ?? [:] {
                _ = try? PropertySet(bytes: stream).serialized()
            }
        }
        let changes = [
            OfficeChange(group: OfficeSection.summary, name: "Title", value: String(repeating: "fuzz ", count: 40)),
            OfficeChange(group: OfficeSection.custom, name: "Fuzz", value: "1"),
        ]
        if let saved = try? OLE.write(bytes, changes: changes) {
            _ = try? OLE.read(saved)
        }
        return readable
    }

    @Test func mutatedOfficeFilesNeverTrap() throws {
        let iterations = Int(Self.setting("METADATA_FUZZ_ITERATIONS") ?? UInt64(Self.defaultIterations))
        var random = Random(state: Self.setting("METADATA_FUZZ_SEED") ?? Self.defaultSeed)
        let originals = try Self.fixtures.map { ($0, try [UInt8](Data(contentsOf: Support.fixture($0)))) } + Self.seeds

        let start = Date()
        var readable = 0
        for iteration in 0..<iterations {
            let which = random.below(originals.count)
            var bytes = originals[which].1
            Self.mutate(&bytes, &random)
            let one = Date()
            if Self.exercise(bytes) { readable += 1 }
            let seconds = Date().timeIntervalSince(one)
            #expect(seconds < 2, "iteration \(iteration) on \(originals[which].0) took \(seconds)s")
        }
        // Both outcomes must stay common, or the mutations have stopped reaching the parsers' depths.
        #expect(readable > iterations / 10, "\(readable) of \(iterations) mutated files were readable")
        #expect(readable < iterations, "every mutated file was readable")
        if iterations == Self.defaultIterations {
            #expect(Date().timeIntervalSince(start) < Self.budget)
        }
    }
}
