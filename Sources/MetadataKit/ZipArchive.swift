import Foundation

/// Reads a ZIP file and rewrites chosen entries in place. Every other entry is copied
/// byte for byte, so the compressed data, order and headers of untouched parts never change.
struct ZipArchive {
    struct Entry {
        var name: String
        var record: [UInt8]
        var localOffset: Int
        var flags: Int { record.u16(8) }
        var method: Int { record.u16(10) }
        var compressedSize: Int { record.u32(20) }
        var uncompressedSize: Int { record.u32(24) }
    }

    /// All XML in a file together, and one entry of it, when unpacked.
    static let maxXMLSize = 256 << 20
    static let maxEntrySize = 64 << 20
    /// Packing makes data that can't be packed a little larger.
    private static let maxPackingLoss = 1 << 20

    let bytes: [UInt8]
    private(set) var entries: [Entry] = []
    private let cdOffset: Int
    private let comment: [UInt8]

    init(bytes: [UInt8]) throws {
        self.bytes = bytes
        var eocd = -1
        var i = bytes.count - 22
        while i >= max(0, bytes.count - 22 - 0xFFFF) {
            if bytes.u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw MetadataError.malformed(detail: "Not a ZIP file") }
        let total = bytes.u16(eocd + 10)
        cdOffset = bytes.u32(eocd + 16)
        if total == 0xFFFF || cdOffset == 0xFFFF_FFFF { throw MetadataError.tooLarge(detail: "ZIP64") }
        comment = bytes.slice(eocd + 22, bytes.u16(eocd + 20))

        guard cdOffset <= eocd else { throw MetadataError.malformed(detail: "ZIP central directory offset") }
        var xmlSize = 0
        var names = Set<String>()
        var offsets = Set<Int>()
        var p = cdOffset
        for _ in 0..<total {
            guard bytes.u32(p) == 0x0201_4b50 else { throw MetadataError.malformed(detail: "Corrupt ZIP directory") }
            let n = bytes.u16(p + 28), m = bytes.u16(p + 30), k = bytes.u16(p + 32)
            let record = bytes.slice(p, 46 + n + m + k)
            guard record.count == 46 + n + m + k else { throw MetadataError.malformed(detail: "Corrupt ZIP directory") }
            let name = String(decoding: record[46..<46 + n], as: UTF8.self)
            let entry = Entry(name: name, record: record, localOffset: record.u32(42))
            guard names.insert(name).inserted, offsets.insert(entry.localOffset).inserted,
                  entry.localOffset + 30 <= cdOffset, bytes.u32(entry.localOffset) == 0x0403_4b50 else {
                throw MetadataError.malformed(detail: "Invalid or duplicate ZIP entry")
            }
            if name.hasSuffix(".xml") || name.hasSuffix(".rels") {
                xmlSize += entry.uncompressedSize
                guard xmlSize <= Self.maxXMLSize else { throw MetadataError.tooLarge(detail: "Total XML size") }
            }
            entries.append(entry)
            p += record.count
        }
    }

    func entry(named name: String) -> Entry? { entries.first { $0.name == name } }

    func read(_ name: String, limit: Int = maxEntrySize) throws -> [UInt8]? {
        guard let e = entry(named: name) else { return nil }
        let h = e.localOffset
        guard bytes.u32(h) == 0x0403_4b50 else { throw MetadataError.malformed(detail: "Corrupt ZIP entry") }
        let start = h + 30 + bytes.u16(h + 26) + bytes.u16(h + 28)
        guard e.flags & 1 == 0, start + e.compressedSize <= cdOffset,
              String(decoding: bytes.slice(h + 30, bytes.u16(h + 26)), as: UTF8.self) == name else {
            throw MetadataError.malformed(detail: "Inconsistent ZIP entry")
        }
        guard e.uncompressedSize <= limit, e.compressedSize <= limit + Self.maxPackingLoss else {
            throw MetadataError.tooLarge(detail: "ZIP entry")
        }
        let raw = bytes.slice(start, e.compressedSize)
        let output: [UInt8]
        switch e.method {
        case 0: output = raw
        case 8: output = try Inflate.raw(raw, limit: e.uncompressedSize)
        default: throw MetadataError.unsupportedCompression(detail: "ZIP method \(e.method)")
        }
        guard output.count == e.uncompressedSize, Int(Self.crc32(output)) == e.record.u32(16) else {
            throw MetadataError.malformed(detail: "Corrupt ZIP data")
        }
        return output
    }

    /// Returns a new archive in which `replacements` are rewritten (or appended when missing) and
    /// `removing` entries are dropped. A rewritten entry keeps its local header fields, extra
    /// field, flags and data descriptor style; new entries copy them from an existing entry.
    func patched(_ replacements: [String: [UInt8]], removing: Set<String> = []) throws -> [UInt8] {
        let ordered = entries.sorted { $0.localOffset < $1.localOffset }
        var out = Array(bytes[0..<(ordered.first?.localOffset ?? cdOffset)])
        var records: [Int: [UInt8]] = [:]

        for (i, e) in ordered.enumerated() where !removing.contains(e.name) {
            try Task.checkCancellation()
            let end = i + 1 < ordered.count ? ordered[i + 1].localOffset : cdOffset
            guard e.localOffset + 30 + bytes.u16(e.localOffset + 26) + bytes.u16(e.localOffset + 28) + e.compressedSize <= end else {
                throw MetadataError.malformed(detail: "Overlapping ZIP entries")
            }
            var record = e.record
            record.put32(out.count, at: 42)
            if let data = replacements[e.name] {
                let h = e.localOffset
                guard bytes.u32(h) == 0x0403_4b50 else { throw MetadataError.malformed(detail: "Corrupt ZIP entry") }
                var local = bytes.slice(h, 30 + bytes.u16(h + 26) + bytes.u16(h + 28))
                let method = e.method == 0 ? 0 : 8
                let stored = try Self.encode(data, method: method)
                let crc = Int(Self.crc32(data))
                record.put16(method, at: 10)
                record.put32(crc, at: 16)
                record.put32(stored.count, at: 20)
                record.put32(data.count, at: 24)
                local.put16(method, at: 8)
                let descriptor = e.flags & 0x0008 != 0
                if !descriptor || local.u32(14) != 0 || local.u32(18) != 0 {
                    local.put32(crc, at: 14)
                    local.put32(stored.count, at: 18)
                    local.put32(data.count, at: 22)
                }
                out += local + stored
                if descriptor {
                    let dataEnd = h + local.count + e.compressedSize
                    if bytes.u32(dataEnd) == 0x0807_4b50 { out.append32(0x0807_4b50) }
                    out.append32(crc)
                    out.append32(stored.count)
                    out.append32(data.count)
                }
            } else {
                out += bytes[e.localOffset..<end]
            }
            records[e.localOffset] = record
        }

        let existing = Set(entries.map(\.name))
        let template = entries.first { $0.name == "[Content_Types].xml" } ?? entries.first
        var added: [[UInt8]] = []
        for (name, data) in replacements.sorted(by: { $0.key < $1.key }) where !existing.contains(name) {
            let stored = try Self.encode(data, method: 8)
            let nameBytes = Array(name.utf8)
            var record = template.map { Array($0.record.prefix(46)) } ?? [UInt8](repeating: 0, count: 46)
            record.put32(0x0201_4b50, at: 0)
            if template == nil { record.put16(20, at: 4); record.put16(20, at: 6); record.put16(0x21, at: 14) }
            record.put16(record.u16(8) & ~0x0008, at: 8)
            record.put16(8, at: 10)
            record.put32(Int(Self.crc32(data)), at: 16)
            record.put32(stored.count, at: 20)
            record.put32(data.count, at: 24)
            record.put16(nameBytes.count, at: 28)
            for field in [30, 32, 34, 36] { record.put16(0, at: field) }
            record.put32(out.count, at: 42)
            record += nameBytes
            var local = [UInt8](repeating: 0, count: 30)
            local.put32(0x0403_4b50, at: 0)
            for (to, from) in [(4, 6), (6, 8), (8, 10), (10, 12), (12, 14)] { local.put16(record.u16(from), at: to) }
            local.put32(record.u32(16), at: 14)
            local.put32(record.u32(20), at: 18)
            local.put32(record.u32(24), at: 22)
            local.put16(nameBytes.count, at: 26)
            out += local + nameBytes + stored
            added.append(record)
        }

        let newCD = out.count
        let kept = entries.filter { !removing.contains($0.name) }
        for e in kept {
            guard let record = records[e.localOffset] else { throw MetadataError.malformed(detail: "Missing ZIP record") }
            out += record
        }
        for r in added { out += r }
        let cdSize = out.count - newCD

        var eocd = [UInt8](repeating: 0, count: 22)
        eocd.put32(0x0605_4b50, at: 0)
        eocd.put16(kept.count + added.count, at: 8)
        eocd.put16(kept.count + added.count, at: 10)
        eocd.put32(cdSize, at: 12)
        eocd.put32(newCD, at: 16)
        eocd.put16(comment.count, at: 20)
        return out + eocd + comment
    }

    private static func encode(_ data: [UInt8], method: Int) throws -> [UInt8] {
        if method == 0 { return data }
        guard let out = try? (Data(data) as NSData).compressed(using: .zlib) else {
            throw MetadataError.malformed(detail: "Cannot compress data")
        }
        return [UInt8](out as Data)
    }

    private static let crcTable: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func crc32(_ data: [UInt8]) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crcTable[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}
