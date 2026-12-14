import Foundation
@testable import MetadataKit

/// Builds small, valid OLE compound files in code, so tests can corrupt one field at a time
/// and check that the parser rejects the result instead of trapping or exhausting memory.
///
/// Layout (sector numbers):
/// - 0: FAT
/// - 1: directory (Root Entry, then `\u{05}SummaryInformation`)
/// - 2: miniFAT
/// - 3: mini stream (the Root Entry's chain), holding the SummaryInformation stream
struct CraftedCompoundFile {
    static let free = 0xFFFF_FFFF
    static let endOfChain = 0xFFFF_FFFE
    static let fatSector = 0xFFFF_FFFD
    static let summaryName = "\u{05}SummaryInformation"

    let sectorSize: Int
    var bytes: [UInt8]

    /// - Parameters:
    ///   - shift: 9 for 512-byte sectors (version 3), 12 for 4096-byte sectors (version 4).
    ///   - summary: the SummaryInformation stream; it must fit in one sector of the mini stream.
    init(shift: Int = 9, summary: [UInt8] = CraftedCompoundFile.propertySet([(2, CraftedCompoundFile.lpstr("Title"))])) {
        sectorSize = 1 << shift
        let miniSlots = (summary.count + 63) / 64
        precondition(miniSlots * 64 <= sectorSize, "summary stream must fit in one mini-stream sector")

        var header = [UInt8](repeating: 0, count: 512)
        header.replaceSubrange(0..<8, with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
        header.put16(0x3E, at: 0x18)
        header.put16(shift == 9 ? 3 : 4, at: 0x1A)
        header.put16(0xFFFE, at: 0x1C)
        header.put16(shift, at: 0x1E)
        header.put16(6, at: 0x20)
        header.put32(1, at: 0x2C)                 // FAT sectors
        header.put32(1, at: 0x30)                 // first directory sector
        header.put32(4096, at: 0x38)              // mini stream cutoff
        header.put32(2, at: 0x3C)                 // first miniFAT sector
        header.put32(1, at: 0x40)                 // miniFAT sectors
        header.put32(Self.endOfChain, at: 0x44)   // first DIFAT sector
        header.put32(0, at: 0x48)                 // DIFAT sectors
        header.put32(0, at: 0x4C)                 // DIFAT[0] = sector 0
        for k in 1..<109 { header.put32(Self.free, at: 0x4C + 4 * k) }
        bytes = header + [UInt8](repeating: 0, count: sectorSize - 512)

        var fat = [Int](repeating: Self.free, count: sectorSize / 4)
        fat[0] = Self.fatSector
        fat[1] = Self.endOfChain
        fat[2] = Self.endOfChain
        fat[3] = Self.endOfChain
        bytes += Self.table(fat)

        var directory = [UInt8](repeating: 0, count: sectorSize)
        Self.entry(&directory, at: 0, name: "Root Entry", type: 5, child: 1, start: 3, size: miniSlots * 64)
        Self.entry(&directory, at: 128, name: Self.summaryName, type: 2, child: Self.free, start: 0, size: summary.count)
        for k in 2..<(sectorSize / 128) { Self.entry(&directory, at: 128 * k, name: "", type: 0, child: Self.free, start: 0, size: 0) }
        bytes += directory

        var miniFAT = [Int](repeating: Self.free, count: sectorSize / 4)
        for m in 0..<miniSlots { miniFAT[m] = m + 1 < miniSlots ? m + 1 : Self.endOfChain }
        bytes += Self.table(miniFAT)

        bytes += summary + [UInt8](repeating: 0, count: sectorSize - summary.count)
    }

    func offset(ofSector s: Int) -> Int { (s + 1) * sectorSize }

    /// Byte offset of directory entry `i` (all entries live in sector 1).
    func entryOffset(_ i: Int) -> Int { offset(ofSector: 1) + 128 * i }

    mutating func setFAT(_ index: Int, _ value: Int) { bytes.put32(value, at: offset(ofSector: 0) + 4 * index) }
    mutating func setMiniFAT(_ index: Int, _ value: Int) { bytes.put32(value, at: offset(ofSector: 2) + 4 * index) }

    // MARK: Pieces

    private static func table(_ values: [Int]) -> [UInt8] {
        var out: [UInt8] = []
        for v in values { out.append32(v) }
        return out
    }

    private static func entry(_ d: inout [UInt8], at o: Int, name: String, type: Int, child: Int, start: Int, size: Int) {
        let units = Array(name.utf16)
        for (k, u) in units.enumerated() { d.put16(Int(u), at: o + 2 * k) }
        d.put16(units.isEmpty ? 0 : 2 * (units.count + 1), at: o + 64)
        d[o + 66] = UInt8(type)
        d[o + 67] = 1
        d.put32(Self.free, at: o + 68)
        d.put32(Self.free, at: o + 72)
        d.put32(child, at: o + 76)
        d.put32(start, at: o + 116)
        d.put64(UInt64(size), at: o + 120)
    }

    /// A one-section property set (FMTID_SummaryInformation) holding `properties` in order.
    static func propertySet(_ properties: [(id: Int, raw: [UInt8])]) -> [UInt8] {
        var out: [UInt8] = []
        out.append16(0xFFFE)
        out.append16(0)
        out.append32(0x0002_0A00)
        out += [UInt8](repeating: 0, count: 16)
        out.append32(1)
        out += [0xE0, 0x85, 0x9F, 0xF2, 0xF9, 0x4F, 0x68, 0x10, 0xAB, 0x91, 0x08, 0x00, 0x2B, 0x27, 0xB3, 0xD9]
        out.append32(48)
        var body: [UInt8] = []
        var cursor = 8 + 8 * properties.count
        var table: [UInt8] = []
        var values: [UInt8] = []
        for p in properties {
            table.append32(p.id)
            table.append32(cursor)
            values += p.raw
            cursor += p.raw.count
        }
        body.append32(8 + table.count + values.count)
        body.append32(properties.count)
        return out + body + table + values
    }

    /// A VT_LPSTR value (code page text, NUL-terminated, padded to 4 bytes).
    static func lpstr(_ text: String) -> [UInt8] {
        var raw: [UInt8] = []
        let data = Array(text.utf8) + [0]
        raw.append32(0x1E)
        raw.append32(data.count)
        raw += data
        while raw.count % 4 != 0 { raw.append(0) }
        return raw
    }
}

/// Runs `body` and reports how long it took, so tests can bound the work a crafted file causes.
func elapsed(_ body: () throws -> Void) rethrows -> TimeInterval {
    let start = Date()
    try body()
    return Date().timeIntervalSince(start)
}
