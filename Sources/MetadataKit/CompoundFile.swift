import Foundation

/// Edits OLE compound files (.doc, .ppt, .xls) in place. Only the sectors of the rewritten
/// stream and the allocation tables change; every other byte of the file stays as it was.
///
/// Every table and chain is checked against the file itself: a sector must start inside the file,
/// no chain may visit a sector twice, and sizes are bounded by the file's length. A crafted file
/// therefore throws `MetadataError.malformed` instead of looping, trapping or exhausting memory.
struct CompoundFile {
    private static let free = 0xFFFF_FFFF
    private static let endOfChain = 0xFFFF_FFFE
    private static let fatSector = 0xFFFF_FFFD

    private(set) var bytes: [UInt8]
    private let sectorSize: Int
    private let miniCutoff: Int
    private var fat: [Int] = []
    private var fatSectors: [Int] = []
    private var miniFAT: [Int] = []
    private var miniFATSectors: [Int] = []
    private var directory: [Int] = []
    private var rootChain: [Int] = []

    init(bytes: [UInt8]) throws {
        self.bytes = bytes
        let signature: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        guard bytes.count >= 512, Array(bytes[0..<8]) == signature else {
            throw MetadataError.malformed(detail: "Not an OLE compound file")
        }
        let shift = bytes.u16(0x1E)
        guard shift == 9 || shift == 12, bytes.u16(0x20) == 6 else {
            throw MetadataError.unsupportedStructure(detail: "OLE sector size")
        }
        sectorSize = 1 << shift
        miniCutoff = bytes.u32(0x38)

        let fatCount = bytes.u32(0x2C)
        guard fatCount <= sectorsInFile else { throw MetadataError.malformed(detail: "OLE FAT larger than the file") }
        var difat = (0..<109).map { bytes.u32(0x4C + 4 * $0) }
        var next = bytes.u32(0x44)
        var visited = Set<Int>()
        while next != Self.endOfChain, next != Self.free {
            let o = offset(of: next)
            guard visited.insert(next).inserted, o + sectorSize <= bytes.count else {
                throw MetadataError.malformed(detail: "Corrupt OLE DIFAT chain")
            }
            difat += (0..<(sectorSize / 4 - 1)).map { bytes.u32(o + 4 * $0) }
            next = bytes.u32(o + sectorSize - 4)
        }
        fatSectors = Array(difat.filter { $0 != Self.free }.prefix(fatCount))
        guard Set(fatSectors).count == fatSectors.count else { throw MetadataError.malformed(detail: "OLE FAT sector listed twice") }
        for s in fatSectors {
            let o = offset(of: s)
            guard o + sectorSize <= bytes.count else { throw MetadataError.malformed(detail: "Corrupt OLE file") }
            fat += (0..<(sectorSize / 4)).map { bytes.u32(o + 4 * $0) }
        }

        directory = try chain(from: bytes.u32(0x30))
        miniFATSectors = try chain(from: bytes.u32(0x3C))
        guard !directory.isEmpty, (directory + miniFATSectors).allSatisfy({ offset(of: $0) + sectorSize <= bytes.count }) else {
            throw MetadataError.malformed(detail: "Corrupt OLE file")
        }
        for s in miniFATSectors {
            let o = offset(of: s)
            miniFAT += (0..<(sectorSize / 4)).map { bytes.u32(o + 4 * $0) }
        }
        rootChain = try chain(from: entryStart(0))
    }

    // MARK: Streams

    /// A stream directly inside the root storage. Embedded objects (for example under
    /// ObjectPool) carry their own SummaryInformation streams, which must not be picked up.
    func streamIndex(named name: String) -> Int? {
        let count = directory.count * sectorSize / 128
        var stack = [bytes.u32(entryOffset(0) + 76)]
        var visited = Set<Int>()
        while let i = stack.popLast() {
            guard i < count, visited.insert(i).inserted else { continue }
            if entryType(i) == 2 && entryName(i) == name { return i }
            stack.append(bytes.u32(entryOffset(i) + 68))
            stack.append(bytes.u32(entryOffset(i) + 72))
        }
        return nil
    }

    func allStreams() throws -> [String: [UInt8]] {
        var out: [String: [UInt8]] = [:]
        for i in 0..<(directory.count * sectorSize / 128) where entryType(i) == 2 {
            out["\(i):\(entryName(i))"] = try read(i)
        }
        return out
    }

    func read(_ index: Int) throws -> [UInt8] {
        let size = try entrySize(index)
        if size == 0 { return [] }
        var out: [UInt8] = []
        if size < miniCutoff {
            for m in try miniChain(from: entryStart(index)) {
                let (o, ok) = miniOffset(m)
                guard ok else { throw MetadataError.malformed(detail: "Corrupt OLE stream") }
                out += bytes[o..<o + 64]
            }
        } else {
            for s in try chain(from: entryStart(index)) {
                let o = offset(of: s)
                guard o + sectorSize <= bytes.count else { throw MetadataError.malformed(detail: "Corrupt OLE stream") }
                out += bytes[o..<o + sectorSize]
            }
        }
        guard out.count >= size else { throw MetadataError.malformed(detail: "Corrupt OLE stream") }
        return Array(out.prefix(size))
    }

    mutating func write(_ index: Int, _ data: [UInt8]) throws {
        let oldSize = try entrySize(index)
        if oldSize > 0 {
            if oldSize < miniCutoff {
                for m in try miniChain(from: entryStart(index)) {
                    miniFAT[m] = Self.free
                    zeroMini(m)
                }
            } else {
                for s in try chain(from: entryStart(index)) {
                    fat[s] = Self.free
                    zero(sector: s)
                }
            }
        }

        var start = Self.endOfChain
        if !data.isEmpty {
            if data.count < miniCutoff {
                let count = (data.count + 63) / 64
                var sectors: [Int] = []
                for _ in 0..<count { sectors.append(try allocMini()) }
                for (i, m) in sectors.enumerated() {
                    miniFAT[m] = i + 1 < count ? sectors[i + 1] : Self.endOfChain
                    let (o, inFile) = miniOffset(m)
                    guard inFile else { throw MetadataError.malformed(detail: "OLE mini sector outside the file") }
                    let chunk = data[(i * 64)..<min(data.count, (i + 1) * 64)]
                    bytes.replaceSubrange(o..<o + 64, with: chunk + [UInt8](repeating: 0, count: 64 - chunk.count))
                }
                guard let first = sectors.first else { throw MetadataError.malformed(detail: "Missing allocated sector") }
                start = first
            } else {
                let count = (data.count + sectorSize - 1) / sectorSize
                var sectors: [Int] = []
                for _ in 0..<count { sectors.append(try allocSector()) }
                for (i, s) in sectors.enumerated() {
                    fat[s] = i + 1 < count ? sectors[i + 1] : Self.endOfChain
                    let o = offset(of: s)
                    let chunk = data[(i * sectorSize)..<min(data.count, (i + 1) * sectorSize)]
                    bytes.replaceSubrange(o..<o + sectorSize, with: chunk + [UInt8](repeating: 0, count: sectorSize - chunk.count))
                }
                guard let first = sectors.first else { throw MetadataError.malformed(detail: "Missing allocated sector") }
                start = first
            }
        }

        let eo = entryOffset(index)
        bytes.put32(start, at: eo + 116)
        bytes.put64(UInt64(data.count), at: eo + 120)
        flushTables()
    }

    // MARK: Allocation

    private mutating func allocSector() throws -> Int {
        if let i = fat.firstIndex(of: Self.free) {
            // A free sector past the end may only extend the file by one sector; a FAT that claims
            // sectors the file does not have must not make the save pad it out by gigabytes.
            guard i <= sectorsInFile else { throw MetadataError.malformed(detail: "OLE FAT covers sectors past the file") }
            ensureFile(containing: i)
            fat[i] = Self.endOfChain
            return i
        }
        let new = fat.count
        guard fatSectors.count < 109, bytes.u32(0x44) == Self.endOfChain || bytes.u32(0x44) == Self.free else {
            throw MetadataError.tooLarge(detail: "OLE FAT cannot grow")
        }
        guard (bytes.count / sectorSize) - 1 <= new, new <= sectorsInFile else {
            throw MetadataError.malformed(detail: "Corrupt OLE file")
        }
        ensureFile(containing: new)
        fat += [Int](repeating: Self.free, count: sectorSize / 4)
        fat[new] = Self.fatSector
        fatSectors.append(new)
        bytes.put32(new, at: 0x4C + 4 * (fatSectors.count - 1))
        bytes.put32(fatSectors.count, at: 0x2C)
        return try allocSector()
    }

    private mutating func allocMini() throws -> Int {
        if let i = miniFAT.firstIndex(of: Self.free) {
            let needed = ((i + 1) * 64 + sectorSize - 1) / sectorSize
            // As with the FAT, a free mini sector may only extend the mini stream by one sector; a
            // miniFAT that claims mini sectors the stream does not have must not grow it 16-fold.
            guard needed <= rootChain.count + 1 else {
                throw MetadataError.malformed(detail: "OLE miniFAT covers sectors past the mini stream")
            }
            while rootChain.count < needed {
                let s = try allocSector()
                if let last = rootChain.last { fat[last] = s } else { bytes.put32(s, at: entryOffset(0) + 116) }
                rootChain.append(s)
            }
            let root = entryOffset(0)
            if try entrySize(0) < (i + 1) * 64 { bytes.put64(UInt64((i + 1) * 64), at: root + 120) }
            miniFAT[i] = Self.endOfChain
            return i
        }
        let s = try allocSector()
        if let last = miniFATSectors.last { fat[last] = s } else { bytes.put32(s, at: 0x3C) }
        miniFATSectors.append(s)
        miniFAT += [Int](repeating: Self.free, count: sectorSize / 4)
        bytes.put32(miniFATSectors.count, at: 0x40)
        return try allocMini()
    }

    private mutating func ensureFile(containing sector: Int) {
        let needed = (sector + 2) * sectorSize
        if bytes.count < needed { bytes += [UInt8](repeating: 0, count: needed - bytes.count) }
    }

    private mutating func zero(sector: Int) {
        let o = offset(of: sector)
        guard o + sectorSize <= bytes.count else { return }
        bytes.replaceSubrange(o..<o + sectorSize, with: [UInt8](repeating: 0, count: sectorSize))
    }

    private mutating func zeroMini(_ m: Int) {
        let (o, ok) = miniOffset(m)
        if ok { bytes.replaceSubrange(o..<o + 64, with: [UInt8](repeating: 0, count: 64)) }
    }

    private mutating func flushTables() {
        for (k, s) in fatSectors.enumerated() {
            let o = offset(of: s)
            for j in 0..<(sectorSize / 4) { bytes.put32(fat[k * (sectorSize / 4) + j], at: o + 4 * j) }
        }
        for (k, s) in miniFATSectors.enumerated() {
            let o = offset(of: s)
            for j in 0..<(sectorSize / 4) { bytes.put32(miniFAT[k * (sectorSize / 4) + j], at: o + 4 * j) }
        }
    }

    // MARK: Layout

    private func offset(of sector: Int) -> Int { (sector + 1) * sectorSize }

    /// Sectors that start inside the file (the last one may be cut short).
    private var sectorsInFile: Int { max(0, (bytes.count + sectorSize - 1) / sectorSize - 1) }

    private func miniOffset(_ m: Int) -> (Int, Bool) {
        let index = m * 64 / sectorSize
        guard index < rootChain.count else { return (0, false) }
        let o = offset(of: rootChain[index]) + (m * 64) % sectorSize
        return (o, o + 64 <= bytes.count)
    }

    /// The sectors of a FAT chain. Each must start inside the file and appear once, so a chain is
    /// never longer than the file has sectors.
    private func chain(from start: Int) throws -> [Int] {
        var out: [Int] = []
        var visited = Set<Int>()
        var s = start
        while s != Self.endOfChain, s != Self.free {
            guard s >= 0, s < fat.count, s < sectorsInFile, visited.insert(s).inserted else {
                throw MetadataError.malformed(detail: "Corrupt OLE file")
            }
            out.append(s)
            s = fat[s]
        }
        return out
    }

    private func miniChain(from start: Int) throws -> [Int] {
        var out: [Int] = []
        var visited = Set<Int>()
        var s = start
        while s != Self.endOfChain, s != Self.free {
            guard s >= 0, s < miniFAT.count, visited.insert(s).inserted else { throw MetadataError.malformed(detail: "Corrupt OLE file") }
            out.append(s)
            s = miniFAT[s]
        }
        return out
    }

    private func entryOffset(_ i: Int) -> Int {
        let per = sectorSize / 128
        return offset(of: directory[i / per]) + (i % per) * 128
    }

    private func entryType(_ i: Int) -> Int { Int(bytes[entryOffset(i) + 66]) }
    private func entryStart(_ i: Int) -> Int { bytes.u32(entryOffset(i) + 116) }
    /// A stream's declared size. Version 3 files (512-byte sectors) only use the low 32 bits; version 4
    /// files store 64 bits, which must still fit in the file.
    private func entrySize(_ i: Int) throws -> Int {
        let o = entryOffset(i) + 120
        let raw = sectorSize == 512 ? UInt64(bytes.u32(o)) : bytes.u64(o)
        guard let size = Int(exactly: raw), size <= bytes.count else {
            throw MetadataError.malformed(detail: "OLE stream larger than the file")
        }
        return size
    }

    private func entryName(_ i: Int) -> String {
        let o = entryOffset(i)
        let n = max(0, min(64, bytes.u16(o + 64)) - 2)
        return String(decoding: (0..<n / 2).map { UInt16(bytes.u16(o + 2 * $0)) }, as: UTF16.self)
    }
}
