import Foundation

/// The parts of a PDF needed to rewrite document metadata: the cross-reference data of the
/// latest revision, its trailer, and the location of every indirect object.
struct PDFFile {
    enum XRef: Equatable {
        case free
        case offset(Int, gen: Int)
        case compressed(stream: Int, index: Int)
    }

    /// An uncompressed indirect object. `body` spans from after `obj` to before `endobj`.
    struct Object {
        var num: Int
        var gen: Int
        var value: PDFValue
        var body: Range<Int>
        var stream: Range<Int>?
    }

    /// A stored copy of an object: a plain object, or an entry inside one copy of an object stream.
    struct StoredCopy {
        /// The plain object, or the copy of the object stream that holds the entry.
        var object: Object
        /// Where the entry sits in the decoded object stream; nil for a plain object.
        var packed: Range<Int>?
        var value: PDFValue
        /// `object` is the copy the latest revision uses (for a packed entry: the current copy of its stream).
        var isCurrent: Bool
    }

    private final class ParseBudget {
        var bytesLeft = 256 << 20
        var parsing = Set<Int>()
        /// Cross-reference entries still allowed across every section, so a few KB of compressed
        /// cross-reference streams cannot expand into hundreds of millions of entries.
        var entriesLeft = PDFFile.maximumXRefEntries

        func spendEntry() throws {
            guard entriesLeft > 0 else { throw MetadataError.tooLarge(detail: "PDF cross-reference entries") }
            entriesLeft -= 1
        }
    }
    private let budget = ParseBudget()
    private static let maximumObjects = 2_000_000
    /// Every object listed twice (a hybrid table plus its stream) at the largest supported size.
    static let maximumXRefEntries = 2 * maximumObjects
    let bytes: [UInt8]
    /// Offsets in the cross-reference data are relative to the `%PDF` header.
    let base: Int
    private(set) var xref: [Int: XRef] = [:]
    /// Locations that later revisions superseded, sorted by object number, newest revision first.
    /// Kept flat (no per-object arrays) so its size stays proportional to the entries read.
    private var superseded: [(num: Int, entry: XRef)] = []
    /// The trailer of every revision, newest first.
    private(set) var trailers: [PDFDict] = []
    private(set) var trailer = PDFDict()
    private(set) var startxref = 0
    private(set) var usesXRefStreams = false
    /// Maps an empty hybrid table to the preceding %%EOF when both describe the same save.
    private(set) var hybridCompanions: [Int: Int] = [:]
    /// Positions of %%EOF markers paired with a section on the actual /Prev chain.
    private(set) var revisionMarkers: Set<Int> = []

    init(bytes: [UInt8]) throws {
        self.bytes = bytes
        guard let header = Self.find(Array("%PDF-".utf8), in: bytes, from: 0, limit: 1024) else {
            throw MetadataError.malformed(detail: "Not a PDF file")
        }
        base = header
        guard let sx = Self.findLast(Array("startxref".utf8), in: bytes, within: 4096) else {
            throw MetadataError.malformed(detail: "PDF has no startxref")
        }
        var p = PDFParser(bytes, at: sx + 9)
        guard let first = p.integer() else { throw MetadataError.malformed(detail: "PDF has no startxref") }
        startxref = first

        var offset: Int? = first
        var visited = Set<Int>()
        var hybrid: (offset: Int, section: Section)?
        var latest = true
        while let off = offset {
            try Task.checkCancellation()
            guard visited.count < 1024, visited.insert(off).inserted, off >= 0, off < bytes.count - base else {
                throw MetadataError.malformed(detail: "Corrupt PDF cross-reference chain")
            }
            let section = try readSection(at: base + off)
            let marker = section.eof(in: bytes, xref: off)
            if let marker { revisionMarkers.insert(marker) }
            if let hybrid, hybrid.section.supplements(section, at: off) {
                hybridCompanions[base + hybrid.offset] = marker
            }
            hybrid = section.trailer["XRefStm"] != nil ? (off, section) : nil
            for (num, entry) in section.entries {
                if xref[num] == nil {
                    xref[num] = entry
                } else if entry != .free {
                    superseded.append((num, entry))
                }
            }
            trailers.append(section.trailer)
            if latest {
                trailer = section.trailer
                usesXRefStreams = section.isStream
                latest = false
            }
            offset = section.trailer["Prev"]?.int
        }
        superseded = superseded.enumerated()
            .sorted { ($0.element.num, $0.offset) < ($1.element.num, $1.offset) }
            .map(\.element)
        guard (0...Self.maximumObjects).contains(size) else { throw MetadataError.tooLarge(detail: "PDF object index") }
        guard trailer["Root"]?.ref != nil else { throw MetadataError.malformed(detail: "PDF has no document catalog") }
    }

    var isEncrypted: Bool { trailer["Encrypt"] != nil }

    /// Signed documents cover their bytes with /ByteRange; any edit would invalidate the signature.
    var isSigned: Bool {
        if Self.find(Array("/ByteRange".utf8), in: bytes, from: 0, limit: bytes.count) != nil { return true }
        guard let root = try? resolve(trailer["Root"])?.dict else { return false }
        if root["Perms"] != nil { return true }
        let form = (try? resolve(root["AcroForm"]))??.dict
        return ((try? resolve(form?["SigFlags"]))??.int ?? 0) & 1 != 0
    }
    var size: Int { trailer["Size"]?.int ?? ((xref.keys.max() ?? 0) + 1) }

    // MARK: Objects

    /// Every location `num` had, the current one first, then those older revisions superseded.
    func history(of num: Int) -> [XRef] {
        var low = 0, high = superseded.count
        while low < high {
            let mid = (low + high) / 2
            if superseded[mid].num < num { low = mid + 1 } else { high = mid }
        }
        let older = superseded[low...].prefix { $0.num == num }.map(\.entry)
        return (xref[num].map { [$0] } ?? []) + older
    }

    /// Every copy of `num` the file still stores: plain copies, and entries in every stored copy of
    /// the object streams that held it. Copies that cannot be parsed any more are skipped.
    func storedCopies(of num: Int) throws -> [StoredCopy] {
        var copies: [StoredCopy] = []
        var seen = Set<Int>()
        for entry in history(of: num) {
            switch entry {
            case .offset(let off, _):
                guard seen.insert(off).inserted, off >= 0, off < bytes.count - base,
                      let obj = try? parseObject(at: base + off), obj.num == num else { continue }
                copies.append(StoredCopy(object: obj, packed: nil, value: obj.value, isCurrent: xref[num] == entry))
            case .compressed(let stream, _):
                for case .offset(let off, _) in history(of: stream) where seen.insert(off).inserted {
                    guard off >= 0, off < bytes.count - base, let stm = try? parseObject(at: base + off), stm.num == stream,
                          let located = try readableEntry(num, inStream: stm) else { continue }
                    var p = PDFParser(located.data, at: located.range.lowerBound)
                    guard let value = try? p.value() else { continue }
                    // Readers find the stream by offset, so the copy at the current offset is the one in use.
                    var isCurrent = false
                    if case .offset(let current, _)? = xref[stream] { isCurrent = current == off }
                    copies.append(StoredCopy(object: stm, packed: located.range, value: value, isCurrent: isCurrent))
                }
            case .free:
                continue
            }
        }
        return copies
    }

    /// An entry of a stored object stream copy, or nil when that copy is damaged. Running out of the
    /// decoding budget or being cancelled is not damage: those stop the caller instead of hiding a copy.
    private func readableEntry(_ num: Int, inStream stm: Object) throws -> (stream: Object, data: [UInt8], range: Range<Int>)? {
        do {
            return try objectStreamEntry(num, inStream: stm)
        } catch let error as MetadataError {
            if case .tooLarge = error { throw error }
            return nil
        }
    }

    func object(_ num: Int) throws -> Object? {
        guard case .offset(let off, let gen) = xref[num] else { return nil }
        guard off >= 0, off < bytes.count - base else { throw MetadataError.malformed(detail: "PDF object offset") }
        let obj = try parseObject(at: base + off)
        guard obj.num == num, obj.gen == gen else { throw MetadataError.malformed(detail: "PDF object \(num) is not where the cross-reference says") }
        return obj
    }

    /// The value of an object wherever it is stored, including inside object streams.
    func value(_ num: Int) throws -> PDFValue? {
        switch xref[num] {
        case .offset?: return try object(num)?.value
        case .compressed(let stream, let index)?:
            guard let located = try objectStreamEntry(num, in: stream) else { return nil }
            _ = index
            var q = PDFParser(located.data, at: located.range.lowerBound)
            return try q.value()
        default: return nil
        }
    }

    /// The decoded data of object stream `stream` and the byte range object `num` occupies in it.
    func objectStreamEntry(_ num: Int, in stream: Int) throws -> (stream: Object, data: [UInt8], range: Range<Int>)? {
        guard let stm = try object(stream) else { return nil }
        return try objectStreamEntry(num, inStream: stm)
    }

    /// The same, in one particular stored copy of an object stream.
    func objectStreamEntry(_ num: Int, inStream stm: Object) throws -> (stream: Object, data: [UInt8], range: Range<Int>)? {
        guard let range = stm.stream, let dict = stm.value.dict,
              let n = dict["N"]?.int, let first = dict["First"]?.int, n >= 0, first >= 0, n < 10_000_000 else { return nil }
        let data = try decode(Array(bytes[range]), dict: dict)
        var p = PDFParser(data)
        var offsets: [(num: Int, offset: Int)] = []
        for _ in 0..<n {
            guard let objNum = p.integer(), let objOff = p.integer(), objOff >= 0 else { return nil }
            offsets.append((objNum, objOff))
        }
        guard first <= data.count, offsets.allSatisfy({ $0.offset <= data.count - first }),
              let mine = offsets.first(where: { $0.num == num }), first + mine.offset < data.count else { return nil }
        let end = offsets.map(\.offset).filter { $0 > mine.offset }.min().map { first + $0 } ?? data.count
        return (stm, data, (first + mine.offset)..<min(end, data.count))
    }

    func resolve(_ v: PDFValue?) throws -> PDFValue? {
        if let r = v?.ref { return try value(r.num) }
        return v
    }

    func parseObject(at offset: Int) throws -> Object {
        guard bytes.indices.contains(offset), budget.parsing.count < 64, budget.parsing.insert(offset).inserted else {
            throw MetadataError.malformed(detail: "Invalid PDF object reference")
        }
        defer { budget.parsing.remove(offset) }
        var p = PDFParser(bytes, at: offset)
        guard let num = p.integer(), let gen = p.integer(), p.expect("obj") else {
            throw MetadataError.malformed(detail: "Malformed PDF object")
        }
        let bodyStart = p.i
        let value = try p.value()
        var stream: Range<Int>?
        let afterValue = p.i
        if p.expect("stream") {
            var start = p.i
            if start < bytes.count, bytes[start] == 13 { start += 1 }
            if start < bytes.count, bytes[start] == 10 { start += 1 }
            var end: Int?
            if let length = try resolve(value.dict?["Length"])?.int, length >= 0, length <= bytes.count - start {
                var q = PDFParser(bytes, at: start + length)
                if q.expect("endstream") {
                    end = start + length
                    p.i = q.i
                }
            }
            if end == nil {
                guard let e = Self.find(Array("endstream".utf8), in: bytes, from: start, limit: bytes.count - start) else {
                    throw MetadataError.malformed(detail: "Unterminated PDF stream")
                }
                var trimmed = e
                if trimmed > start, bytes[trimmed - 1] == 10 { trimmed -= 1 }
                if trimmed > start, bytes[trimmed - 1] == 13 { trimmed -= 1 }
                end = trimmed
                p.i = e + 9
            }
            guard let end else { throw MetadataError.malformed(detail: "Missing stream boundary") }
            stream = start..<end
        } else {
            p.i = afterValue
        }
        guard let end = p.token(), end.text == "endobj" else { throw MetadataError.malformed(detail: "PDF object \(num) has no endobj") }
        return Object(num: num, gen: gen, value: value, body: bodyStart..<end.start, stream: stream)
    }

    func decode(_ data: [UInt8], dict: PDFDict) throws -> [UInt8] {
        let filters: [PDFValue]
        switch try resolve(dict["Filter"]) {
        case nil, .null?: filters = []
        case .array(let a)?: filters = a
        case let f?: filters = [f]
        }
        var out = data
        var parms: [PDFValue] = []
        switch try resolve(dict["DecodeParms"]) {
        case .array(let a)?: parms = a
        case let d?: parms = [d]
        case nil: break
        }
        for (k, f) in filters.enumerated() {
            guard case .name("FlateDecode") = f else { throw MetadataError.unsupportedCompression(detail: "PDF filter") }
            out = try Inflate.zlib(out, limit: min(64 << 20, budget.bytesLeft))
            budget.bytesLeft -= out.count
            if k < parms.count, let p = try resolve(parms[k])?.dict, let predictor = p["Predictor"]?.int, predictor > 1 {
                let columns = p["Columns"]?.int ?? 1, colors = p["Colors"]?.int ?? 1, bits = p["BitsPerComponent"]?.int ?? 8
                guard predictor >= 10, (1...max(1, out.count)).contains(columns), (1...4).contains(colors), [1, 2, 4, 8, 16].contains(bits) else {
                    throw MetadataError.unsupportedCompression(detail: "PDF predictor")
                }
                out = try Inflate.unpredict(out, columns: columns, colors: colors, bits: bits)
            }
        }
        return out
    }

    // MARK: Cross-reference sections

    private struct Section {
        var entries: [Int: XRef]
        var trailer: PDFDict
        var isStream: Bool
        var end: Int

        /// Bind the marker to the parsed section, never to a startxref inside a comment.
        func eof(in bytes: [UInt8], xref: Int) -> Int? {
            var p = PDFParser(bytes, at: end)
            guard p.expect("startxref"), p.integer() == xref else { return nil }
            while p.i < bytes.count, PDFParser.isWhite(bytes[p.i]) { p.i += 1 }
            return bytes[p.i...].starts(with: "%%EOF".utf8) ? p.i : nil
        }

        func matchesTrailer(_ other: PDFDict) -> Bool {
            trailer["Root"]?.ref != nil && trailer["Size"]?.int != nil &&
                Set(trailer.entries.map(\.key)).count == trailer.entries.count &&
                Set(other.entries.map(\.key)).count == other.entries.count &&
                ["Size", "Root", "Info", "Encrypt", "ID"].allSatisfy { trailer[$0] == other[$0] }
        }

        func supplements(_ previous: Section, at offset: Int) -> Bool {
            guard !isStream, !previous.isStream, let stream = trailer["XRefStm"]?.int, stream >= 0, stream < offset,
                  previous.entries.values.contains(.offset(stream, gen: 0)),
                  matchesTrailer(previous.trailer) else { return false }
            // A hybrid stream may supply compressed objects marked free by the classic
            // table, but it must never replace or delete an existing live object.
            return entries.allSatisfy { number, entry in
                if previous.entries[number] == entry { return true }
                if case .compressed = entry { return previous.entries[number] == .free }
                return false
            }
        }
    }

    private mutating func readSection(at offset: Int) throws -> Section {
        var p = PDFParser(bytes, at: offset)
        if p.expect("xref") {
            var entries: [Int: XRef] = [:]
            while true {
                let saved = p.i
                if p.expect("trailer") { break }
                p.i = saved
                guard let start = p.integer(), let count = p.integer(), start >= 0, count >= 0, count <= Self.maximumObjects, start <= Self.maximumObjects - count else {
                    throw MetadataError.malformed(detail: "Corrupt PDF cross-reference table")
                }
                for k in 0..<count {
                    guard let off = p.integer(), let gen = p.integer(), let kind = p.token()?.text else {
                        throw MetadataError.malformed(detail: "Corrupt PDF cross-reference table")
                    }
                    guard off >= 0, off < Int.max - base, gen >= 0 else { throw MetadataError.malformed(detail: "PDF offset") }
                    try budget.spendEntry()
                    entries[start + k] = kind == "n" ? .offset(off, gen: gen) : .free
                }
            }
            p.skipWhitespace()
            guard p.i < bytes.count, bytes[p.i] == 0x3C else { throw MetadataError.malformed(detail: "Corrupt PDF trailer") }
            let trailer = try p.dictionary()
            if let xs = trailer["XRefStm"]?.int, xs >= 0, xs < bytes.count - base {
                // Hybrid file: the stream locates objects the table lists as free.
                let stream = try readStreamSection(at: base + xs)
                if entries.isEmpty, stream.matchesTrailer(trailer),
                   trailer["Prev"] == stream.trailer["Prev"] || trailer["Prev"]?.int == xs {
                    hybridCompanions[offset] = stream.eof(in: bytes, xref: xs)
                }
                for (num, e) in stream.entries where entries[num] == nil || entries[num] == .free {
                    entries[num] = e
                }
            }
            return Section(entries: entries, trailer: trailer, isStream: false, end: p.i)
        }
        return try readStreamSection(at: offset)
    }

    private func readStreamSection(at offset: Int) throws -> Section {
        let obj = try parseObject(at: offset)
        guard let dict = obj.value.dict, case .name("XRef")? = dict["Type"], let range = obj.stream else {
            throw MetadataError.malformed(detail: "Corrupt PDF cross-reference stream")
        }
        guard (0...Self.maximumObjects).contains(dict["Size"]?.int ?? 0) else { throw MetadataError.tooLarge(detail: "PDF object index") }
        let data = try decode(Array(bytes[range]), dict: dict)
        guard case .array(let w)? = dict["W"], w.count == 3 else { throw MetadataError.malformed(detail: "Corrupt PDF cross-reference stream") }
        let widths = w.map { $0.int ?? 0 }
        guard widths.contains(where: { $0 > 0 }), widths.allSatisfy({ (0...8).contains($0) }) else { throw MetadataError.malformed(detail: "Corrupt PDF cross-reference stream") }
        let rowSize = widths.reduce(0, +)
        var index: [Int] = [0, dict["Size"]?.int ?? 0]
        if case .array(let ix)? = dict["Index"] { index = ix.map { $0.int ?? 0 } }

        func field(_ row: Int, _ k: Int) -> Int? {
            guard widths[k] > 0 else { return nil }
            var start = row * rowSize
            for j in 0..<k { start += widths[j] }
            var v = 0
            for j in 0..<widths[k] { v = v << 8 | Int(data[start + j]) }
            return v
        }

        // Every row is one byte at the least, so check what the data could hold before building entries.
        guard data.count / rowSize <= budget.entriesLeft else { throw MetadataError.tooLarge(detail: "PDF cross-reference entries") }
        var entries: [Int: XRef] = [:]
        var row = 0
        for pair in stride(from: 0, to: index.count - 1, by: 2) {
            guard index[pair] >= 0, index[pair + 1] >= 0, index[pair + 1] <= Self.maximumObjects,
                  index[pair] <= Self.maximumObjects - index[pair + 1] else { throw MetadataError.malformed(detail: "Corrupt PDF cross-reference stream") }
            for k in 0..<index[pair + 1] {
                guard (row + 1) * rowSize <= data.count else { break }
                let type = field(row, 0) ?? 1
                let a = field(row, 1) ?? 0, c = field(row, 2) ?? 0
                guard a >= 0, a < Int.max - base, c >= 0 else { throw MetadataError.malformed(detail: "PDF offset") }
                try budget.spendEntry()
                switch type {
                case 1: entries[index[pair] + k] = .offset(a, gen: c)
                case 2: entries[index[pair] + k] = .compressed(stream: a, index: c)
                default: entries[index[pair] + k] = .free
                }
                row += 1
            }
        }
        return Section(entries: entries, trailer: dict, isStream: true, end: obj.body.upperBound + "endobj".utf8.count)
    }

    // MARK: Byte search

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int, limit: Int) -> Int? {
        guard from >= 0, from <= hay.count, limit >= 0 else { return nil }
        let end = min(hay.count - needle.count, from + min(limit, hay.count - from))
        guard from <= end else { return nil }
        return hay.withUnsafeBytes { find(needle, in: UnsafeRawBufferPointer(rebasing: $0[from..<end + needle.count])) }.map { from + $0 }
    }

    /// Whole documents are searched for markers, so this leaves the work to the C library.
    static func find(_ needle: [UInt8], in hay: UnsafeRawBufferPointer) -> Int? {
        guard !needle.isEmpty, let start = hay.baseAddress,
              let match = needle.withUnsafeBytes({ memmem(start, hay.count, $0.baseAddress, $0.count) }) else { return nil }
        return start.distance(to: match)
    }

    static func findLast(_ needle: [UInt8], in hay: [UInt8], within: Int) -> Int? {
        guard let first = needle.first, within >= 0 else { return nil }
        var k = hay.count - needle.count
        let stop = max(0, hay.count - within)
        while k >= stop {
            if hay[k] == first, hay[k..<k + needle.count].elementsEqual(needle) { return k }
            k -= 1
        }
        return nil
    }
}
