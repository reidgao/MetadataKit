import Foundation
import Testing
@testable import MetadataKit

/// Crafted legacy Office files. Each must be rejected with a `MetadataError`, quickly, instead of
/// trapping or exhausting memory.
@Suite struct CompoundFileHardeningTests {
    /// Generous for a debug build; the unfixed parser needed seconds and gigabytes for these inputs.
    private static let budget: TimeInterval = 1

    private func expectRejected(_ bytes: [UInt8], _ comment: Comment) throws {
        let seconds = elapsed {
            #expect(throws: MetadataError.self, comment) { try CompoundFile(bytes: bytes) }
            #expect(throws: MetadataError.self, comment) { try OLE.read(bytes) }
        }
        #expect(seconds < Self.budget, comment)
    }

    private func title(_ length: Int) -> [OfficeChange] {
        [OfficeChange(group: OfficeSection.summary, name: "Title", value: String(repeating: "t", count: length))]
    }

    @Test func craftedBaselineIsValid() throws {
        let file = CraftedCompoundFile()
        let entries = try OLE.read(file.bytes)
        #expect(entries.contains { $0.name == "Title" && $0.value == "Title" })
        let saved = try OLE.write(file.bytes, changes: title(20))
        #expect(try OLE.read(saved).contains { $0.name == "Title" && $0.value == String(repeating: "t", count: 20) })
    }

    // MARK: DIFAT and FAT tables

    @Test func difatSelfLoopIsRejected() throws {
        var file = CraftedCompoundFile()
        // Sector 4 is a DIFAT sector whose "next" pointer is itself: 1.5 KB of tables past the header.
        file.setFAT(4, 0xFFFF_FFFC)
        file.bytes += [UInt8](repeating: 0xFF, count: file.sectorSize - 4)
        file.bytes.append32(4)
        file.bytes.put32(4, at: 0x44)
        file.bytes.put32(1, at: 0x48)
        try expectRejected(file.bytes, "DIFAT self-loop")
        #expect(throws: MetadataError.malformed(detail: "Corrupt OLE DIFAT chain")) { try CompoundFile(bytes: file.bytes) }
    }

    @Test func difatChainCycleIsRejected() throws {
        var file = CraftedCompoundFile()
        // Sectors 4 and 5 point at each other.
        for (sector, next) in [(4, 5), (5, 4)] {
            file.setFAT(sector, 0xFFFF_FFFC)
            file.bytes += [UInt8](repeating: 0xFF, count: file.sectorSize - 4)
            file.bytes.append32(next)
        }
        file.bytes.put32(4, at: 0x44)
        file.bytes.put32(2, at: 0x48)
        try expectRejected(file.bytes, "DIFAT two-sector cycle")
    }

    @Test func fatSectorCountBeyondTheFileIsRejected() throws {
        var file = CraftedCompoundFile()
        file.bytes.put32(0xFFFF_FFFF, at: 0x2C)
        try expectRejected(file.bytes, "numFAT larger than the file")
    }

    @Test func duplicateFATSectorsAreRejected() throws {
        var file = CraftedCompoundFile()
        file.bytes.put32(0, at: 0x4C + 4)
        file.bytes.put32(2, at: 0x2C)
        try expectRejected(file.bytes, "FAT sector listed twice")
    }

    @Test func fatChainCycleIsRejected() throws {
        var file = CraftedCompoundFile()
        file.setFAT(1, 1)
        try expectRejected(file.bytes, "directory chain points at itself")
    }

    @Test func miniFATChainCycleIsRejected() throws {
        var file = CraftedCompoundFile()
        file.setMiniFAT(1, 0)
        let compound = try CompoundFile(bytes: file.bytes)
        let seconds = elapsed {
            #expect(throws: MetadataError.self) { try compound.allStreams() }
            #expect(throws: MetadataError.self) { try OLE.read(file.bytes) }
        }
        #expect(seconds < Self.budget)
    }

    @Test func chainIntoSectorsPastTheFileIsRejected() throws {
        var file = CraftedCompoundFile()
        // The root (mini stream) chain continues into sector 100, which the file does not contain.
        file.setFAT(3, 100)
        file.setFAT(100, CraftedCompoundFile.endOfChain)
        try expectRejected(file.bytes, "chain leaves the file")
    }

    // MARK: 64-bit stream sizes

    @Test(arguments: [UInt64(1) << 63, UInt64.max, UInt64(1) << 40])
    func hugeStreamSizeIsRejected(size: UInt64) throws {
        var file = CraftedCompoundFile(shift: 12)
        file.bytes.put64(size, at: file.entryOffset(1) + 120)
        let seconds = try elapsed {
            let compound = try CompoundFile(bytes: file.bytes)
            let index = try #require(compound.streamIndex(named: CraftedCompoundFile.summaryName))
            #expect(throws: MetadataError.self) { try compound.read(index) }
            #expect(throws: MetadataError.self) { try compound.allStreams() }
            #expect(throws: MetadataError.self) { try OLE.read(file.bytes) }
            #expect(throws: MetadataError.self) { try OLE.write(file.bytes, changes: title(10)) }
        }
        #expect(seconds < Self.budget)
    }

    @Test func rootSizeAt2To63IsRejectedOnSave() throws {
        var file = CraftedCompoundFile(shift: 12)
        file.bytes.put64(UInt64(1) << 63, at: file.entryOffset(0) + 120)
        #expect(throws: MetadataError.self) { try OLE.write(file.bytes, changes: title(10)) }
    }

    // MARK: write path

    @Test func miniSectorPastTheEndOfTheFileIsRejectedOnSave() throws {
        var file = CraftedCompoundFile()
        // The mini stream's only sector is cut short right after the two mini sectors in use, so the
        // third mini sector a longer Title needs would lie past the end of the file.
        file.bytes = Array(file.bytes.prefix(file.offset(ofSector: 3) + 128))
        #expect(try OLE.read(file.bytes).contains { $0.name == "Title" && $0.value == "Title" })
        #expect(throws: MetadataError.malformed(detail: "OLE mini sector outside the file")) {
            try OLE.write(file.bytes, changes: title(200))
        }
    }

    @Test func saveDoesNotGrowTheFileFarPastItsEnd() throws {
        var file = CraftedCompoundFile()
        // The FAT claims sectors 4…126 (none of which exist) are in use; the first free one is 127.
        for s in 4..<127 { file.setFAT(s, CraftedCompoundFile.endOfChain) }
        let changes = [OfficeChange(group: OfficeSection.summary, name: "Comments", value: String(repeating: "c", count: 5000))]
        #expect(throws: MetadataError.malformed(detail: "OLE FAT covers sectors past the file")) {
            try OLE.write(file.bytes, changes: changes)
        }
    }

    @Test(arguments: [9, 12])
    func saveStillGrowsTheMiniStreamOneSectorAtATime(shift: Int) throws {
        // A value of almost the mini-stream cutoff needs several new mini-stream sectors in a row.
        let file = CraftedCompoundFile(shift: shift)
        let saved = try OLE.write(file.bytes, changes: title(3900))
        #expect(try OLE.read(saved).contains { $0.name == "Title" && $0.value == String(repeating: "t", count: 3900) })
    }

    @Test func saveDoesNotGrowTheMiniStreamFarPastItsEnd() throws {
        var file = CraftedCompoundFile(shift: 12)
        let entriesPerSector = file.sectorSize / 4
        // The miniFAT claims every mini sector it covers is in use, across 1 + `extra` sectors (about
        // 1 MB), while the mini stream holds a single sector. The first mini sector a save can take
        // would then lie 16 MB into the mini stream.
        let extra = 255
        for m in 2..<entriesPerSector { file.setMiniFAT(m, CraftedCompoundFile.endOfChain) }
        file.setFAT(2, 4)
        for k in 0..<extra {
            let sector = 4 + k
            file.setFAT(sector, k + 1 < extra ? sector + 1 : CraftedCompoundFile.endOfChain)
            for _ in 0..<entriesPerSector { file.bytes.append32(CraftedCompoundFile.endOfChain) }
        }
        file.bytes.put32(1 + extra, at: 0x40)
        #expect(try OLE.read(file.bytes).contains { $0.name == "Title" && $0.value == "Title" })

        var saved: [UInt8]?
        let seconds = elapsed {
            #expect(throws: MetadataError.malformed(detail: "OLE miniFAT covers sectors past the mini stream")) {
                saved = try OLE.write(file.bytes, changes: title(300))
            }
        }
        #expect(saved.map { $0.count <= 2 * file.bytes.count } ?? true, "save grew \(file.bytes.count) bytes to \(saved?.count ?? 0)")
        #expect(seconds < Self.budget)
    }

    // MARK: property set offsets

    /// A property set section whose table has `count` entries; `offset(k)` gives entry k's offset.
    private func propertySet(count: Int, payload: Int, offset: (Int) -> Int) -> [UInt8] {
        var out = Array(CraftedCompoundFile.propertySet([]).prefix(48))
        out.append32(8 + 8 * count + payload)
        out.append32(count)
        for k in 0..<count {
            out.append32(k + 2)
            out.append32(offset(k))
        }
        return out + [UInt8](repeating: 0, count: payload)
    }

    @Test func duplicatePropertyOffsetsAreRejected() throws {
        let count = 4000
        let bytes = propertySet(count: count, payload: 4096) { _ in 8 + 8 * count }
        let seconds = elapsed {
            #expect(throws: MetadataError.self) { try PropertySet(bytes: bytes) }
        }
        #expect(seconds < Self.budget)
    }

    @Test func propertyOffsetInsideTheTableIsRejected() throws {
        let bytes = propertySet(count: 2, payload: 8) { k in k == 0 ? 8 : 24 }
        #expect(throws: MetadataError.self) { try PropertySet(bytes: bytes) }
    }

    @Test func propertyCountIsCapped() throws {
        let count = PropertySet.maxProperties + 1
        let bytes = propertySet(count: count, payload: 4 * count) { k in 8 + 8 * count + 4 * k }
        #expect(throws: MetadataError.self) { try PropertySet(bytes: bytes) }
    }

    @Test func manyDistinctPropertiesStillParseQuickly() throws {
        let count = PropertySet.maxProperties
        let bytes = propertySet(count: count, payload: 4 * count) { k in 8 + 8 * count + 4 * k }
        var set: PropertySet?
        let seconds = try elapsed { set = try PropertySet(bytes: bytes) }
        #expect(set?.sections.first?.properties.count == count)
        #expect(set?.serialized() == bytes)
        #expect(seconds < Self.budget)
    }

    @Test func propertiesListedOutOfOffsetOrderKeepTheirBytes() throws {
        // Entry order differs from offset order; each property still gets exactly its own bytes,
        // and the table order is kept when the set is written back.
        var bytes = Array(CraftedCompoundFile.propertySet([]).prefix(48))
        let a = CraftedCompoundFile.lpstr("first"), b = CraftedCompoundFile.lpstr("second")
        bytes.append32(8 + 16 + a.count + b.count)
        bytes.append32(2)
        bytes.append32(3); bytes.append32(24 + a.count)
        bytes.append32(2); bytes.append32(24)
        bytes += a + b
        let set = try PropertySet(bytes: bytes)
        #expect(set.property(0, 2)?.raw == a)
        #expect(set.property(0, 3)?.raw == b)
        #expect(set.sections.first?.properties.map(\.id) == [3, 2])
    }
}
