import Foundation

/// Rewrites the document Info dictionary and XMP packet of a PDF. Objects are replaced in
/// place when the new data fits, so the file keeps its size and structure. Otherwise a plain
/// incremental update is appended and the superseded object is blanked, so old values cannot
/// be recovered and no tool leaves its name behind.
enum PDFMetadata {
    enum InfoChange {
        case set(tag: String, text: String)
        case remove(tag: String)
        case removeAll
    }

    private static let renamed: [String: String] = ["CreationDate": "CreateDate", "ModDate": "ModifyDate", "AAPL:Keywords": "AppleKeywords"]
    private static let dateKeys: Set<String> = ["CreationDate", "ModDate", "SourceModified"]

    /// ExifTool's tag name for an Info key (mirrors Image::ExifTool::PDF::NewPDFTag).
    static func tagName(forKey key: String) -> String {
        if let n = renamed[key] { return n }
        func isWord(_ c: UInt8) -> Bool {
            (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || c == 0x5F || c == 0x2D
        }
        var collapsed: [UInt8] = []
        var inRun = false
        for c in key.utf8 {
            if isWord(c) {
                collapsed.append(c)
                inRun = false
            } else if !inRun {
                collapsed.append(0x5F)
                inRun = true
            }
        }
        var out: [UInt8] = []
        var k = 0
        while k < collapsed.count {
            let c = collapsed[k]
            if k == 0, (0x61...0x7A).contains(c) {
                out.append(c - 32)
                k += 1
            } else if c == 0x5F, k + 1 < collapsed.count, (0x61...0x7A).contains(collapsed[k + 1]) {
                out.append(collapsed[k + 1] - 32)
                k += 2
            } else {
                out.append(c)
                k += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func key(forTag tag: String, in entries: [PDFDict.Entry]) -> String {
        if let e = entries.first(where: { tagName(forKey: $0.key) == tag }) { return e.key }
        if let k = renamed.first(where: { $0.value == tag })?.key { return k }
        return tag
    }

    // MARK: Reading

    struct InfoEntry {
        var tag: String
        var text: String
        var editable: Bool
    }

    /// The Info entries, or nil when this PDF cannot be edited natively (encrypted or unreadable).
    static func info(_ bytes: [UInt8]) -> [InfoEntry]? {
        guard let doc = try? PDFFile(bytes: bytes), !doc.isEncrypted else { return nil }
        let resolved: PDFValue?
        do { resolved = try doc.resolve(doc.trailer["Info"]) } catch { return nil }
        return (resolved?.dict?.entries ?? []).map { e in
            let v = (try? doc.resolve(e.value)) ?? e.value
            switch v {
            case .dict: return InfoEntry(tag: tagName(forKey: e.key), text: "", editable: false)
            default: return InfoEntry(tag: tagName(forKey: e.key), text: display(v), editable: true)
            }
        }
    }

    private static func display(_ v: PDFValue) -> String {
        switch v {
        case .string(let s):
            let t = PDFWriter.decodeText(s)
            return displayDate(t) ?? t
        case .name(let n): return n
        case .number(let n): return n
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return a.map(display).joined(separator: ", ")
        case .ref(let n, let g): return "\(n) \(g) R"
        case .null, .dict: return ""
        }
    }

    private static func displayDate(_ s: String) -> String? {
        let re = try? NSRegularExpression(pattern: "^D:(\\d{4})(\\d{2})?(\\d{2})?(\\d{2})?(\\d{2})?(\\d{2})?(Z|[+-]\\d{2}'?\\d{2}'?)?")
        let ns = s as NSString
        guard let m = re?.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func part(_ k: Int, _ d: String) -> String { m.range(at: k).location == NSNotFound ? d : ns.substring(with: m.range(at: k)) }
        var out = "\(part(1, "0000"))-\(part(2, "01"))-\(part(3, "01")) \(part(4, "00")):\(part(5, "00")):\(part(6, "00"))"
        if m.range(at: 7).location != NSNotFound {
            let tz = ns.substring(with: m.range(at: 7)).replacingOccurrences(of: "'", with: "")
            out += tz == "Z" ? "Z" : String(tz.prefix(3)) + ":" + String(tz.dropFirst(3))
        }
        return out
    }

    // MARK: Writing

    static func isSigned(_ bytes: [UInt8]) -> Bool {
        if let doc = try? PDFFile(bytes: bytes) { return doc.isSigned }
        return PDFFile.find(Array("/ByteRange".utf8), in: bytes, from: 0, limit: bytes.count) != nil
    }

    static func write(_ bytes: [UInt8], info: [InfoChange], xmp: [UInt8]?) throws -> [UInt8] {
        let doc = try PDFFile(bytes: bytes)
        guard !doc.isEncrypted else { throw MetadataError.encryptedPDF }
        guard !doc.isSigned else { throw MetadataError.signedPDF }
        var out = bytes
        var appended: [(num: Int, gen: Int, body: [UInt8])] = []
        var trailerOverrides: [(key: String, value: [UInt8])] = []
        var nextNum = doc.size
        var streamRemovals: [Int: Set<Int>] = [:]

        func fit(_ content: [UInt8], into region: Range<Int>) -> [UInt8]? {
            let old = bytes[region]
            let lead = old.prefix(while: PDFParser.isWhite).count
            let trail = lead == old.count ? 0 : old.reversed().prefix(while: PDFParser.isWhite).count
            var body = content
            if lead == 0, let f = body.first, PDFParser.isRegular(f) { body.insert(0x20, at: 0) }
            let room = region.count - lead - trail - body.count
            guard room >= 0 else { return nil }
            if room == 0, trail == 0, let l = body.last, PDFParser.isRegular(l) { return nil }
            return Array(old.prefix(lead)) + body + [UInt8](repeating: 0x20, count: room) + Array(old.suffix(trail))
        }

        /// Replaces an object's value (and stream data) with an empty value of the same kind.
        /// Throws when that cannot be done, so a value meant to be gone is never kept silently.
        func blank(_ obj: PDFFile.Object) throws {
            let filler: String
            switch obj.value {
            case .dict: filler = "<<>>"
            case .array: filler = "[]"
            case .string: filler = "()"
            case .number: filler = "0"
            case .name: filler = "/"
            case .ref: filler = "null"
            case .null, .bool: return
            }
            guard let region = fit(Array(filler.utf8), into: obj.body) else {
                throw MetadataError.unsupportedStructure(detail: "PDF object \(obj.num) cannot be cleared")
            }
            out.replaceSubrange(obj.body, with: region)
        }

        /// Blanks every copy of `num` that earlier revisions still store (and the current one if `all`),
        /// including copies inside object streams. Entries in the current copy of an object stream are
        /// cleared when that stream is rewritten; a superseded copy of an object stream only serves
        /// older revisions, so it is blanked as a whole. Returns the values of the copies it clears.
        @discardableResult
        func blankHistory(_ num: Int, all: Bool) throws -> [PDFValue] {
            var cleared: [PDFValue] = []
            for copy in try doc.storedCopies(of: num) {
                guard copy.packed != nil, copy.isCurrent else {
                    if all || !copy.isCurrent {
                        try blank(copy.object)
                        cleared.append(copy.value)
                    }
                    continue
                }
                var readHere = false
                if case .compressed(let stream, _)? = doc.xref[num], stream == copy.object.num { readHere = true }
                if all || !readHere {
                    streamRemovals[copy.object.num, default: []].insert(num)
                    cleared.append(copy.value)
                }
            }
            return cleared
        }

        /// The objects that the values refer to.
        func references(in values: [PDFValue]) -> [Int] {
            var nums: [Int] = []
            for value in values { PDFCompactor.collect(value, into: &nums) }
            return nums
        }

        /// Whether no current object of that number would lose anything when all its copies are blanked:
        /// it is gone from the latest revision, or it is (still) a dictionary that `stale` recognises.
        func isStale(_ num: Int, _ stale: (PDFDict) -> Bool) -> Bool {
            guard let value = try? doc.value(num) else { return true }
            return value.dict.map(stale) ?? false
        }

        /// Rebuild each affected stream once, even when it holds both the Info dictionary
        /// and indirect strings removed by the same edit. No other object offsets change.
        func blankCompressed(_ numbers: Set<Int>, in stream: Int) throws {
            guard let first = numbers.min(), let located = try doc.objectStreamEntry(first, in: stream),
                  let dict = located.stream.value.dict else { throw MetadataError.malformed(detail: "Invalid object stream") }
            var data = located.data
            for num in numbers {
                guard let item = try doc.objectStreamEntry(num, in: stream), item.range.count >= 2 else {
                    throw MetadataError.unsupportedStructure(detail: "Compressed value cannot be cleared")
                }
                let filler = emptyValue(like: data[item.range])
                guard item.range.count >= filler.count else { throw MetadataError.unsupportedStructure(detail: "Compressed object size") }
                data.replaceSubrange(item.range, with: filler + [UInt8](repeating: 0x20, count: item.range.count - filler.count))
            }
            let compressed = try Deflate.zlib(data)
            let dropped: Set<String> = ["Filter", "DecodeParms", "Length", "DL"]
            let items = dict.entries.filter { !dropped.contains($0.key) }.map { ($0.rawKey, $0.rawValue) } + [
                (Array("/Filter".utf8), Array("/FlateDecode".utf8)),
                (Array("/Length".utf8), Array("\(compressed.count)".utf8)),
            ]
            appended.append((stream, located.stream.gen, PDFWriter.dictionary(items) + Array("\nstream\n".utf8) + compressed + Array("\nendstream".utf8)))
            try blank(located.stream)
        }

        // Info dictionary
        if !info.isEmpty {
            let infoRef = doc.trailer["Info"]?.ref
            let oldObj = try infoRef.flatMap { try doc.object($0.num) }
            var spliceSource: PDFDict?
            var oldDict = PDFDict()
            if let d = oldObj?.value.dict {
                oldDict = d
                spliceSource = d
            } else if case .dict(let d)? = doc.trailer["Info"] {
                oldDict = d
                spliceSource = d
            } else if let r = infoRef, oldObj == nil, let d = try doc.value(r.num)?.dict {
                oldDict = d
            }
            var entries = oldDict.entries
            var dropped: [Int] = []

            for change in info {
                switch change {
                case .removeAll:
                    dropped += entries.compactMap { $0.value.ref?.num }
                    entries.removeAll()
                case .remove(let tag):
                    let key = key(forTag: tag, in: entries)
                    dropped += entries.filter { $0.key == key }.compactMap { $0.value.ref?.num }
                    entries.removeAll { $0.key == key }
                case .set(let tag, let text):
                    let key = key(forTag: tag, in: entries)
                    let value = try infoValue(text, key: key, old: try doc.resolve(entries.first { $0.key == key }?.value))
                    let raw = PDFWriter.bytes(value)
                    if let i = entries.firstIndex(where: { $0.key == key }) {
                        if let r = entries[i].value.ref?.num { dropped.append(r) }
                        entries[i].value = value
                        entries[i].rawValue = raw
                    } else {
                        entries.append(.init(key: key, value: value, rawKey: PDFWriter.name(key), rawValue: raw))
                    }
                }
            }

            let dict = spliceSource.map { PDFWriter.splice(bytes, original: $0, entries: entries) }
                ?? PDFWriter.dictionary(entries.map { ($0.rawKey, $0.rawValue) })
            if let obj = oldObj {
                if let region = fit(dict, into: obj.body) {
                    out.replaceSubrange(obj.body, with: region)
                } else {
                    appended.append((obj.num, obj.gen, dict))
                    try blank(obj)
                }
                dropped += references(in: try blankHistory(obj.num, all: false))
            } else if let r = infoRef {
                appended.append((r.num, r.gen, dict))
                if case .compressed(let stream, _)? = doc.xref[r.num] { streamRemovals[stream, default: []].insert(r.num) }
                dropped += references(in: try blankHistory(r.num, all: false))
            } else if !entries.isEmpty || spliceSource != nil {
                appended.append((nextNum, 0, dict))
                trailerOverrides.append(("Info", Array("\(nextNum) 0 R".utf8)))
                nextNum += 1
                if let direct = spliceSource, let region = fit(Array("<<>>".utf8), into: direct.range) {
                    out.replaceSubrange(direct.range, with: region)
                }
            }

            // Info dictionaries that only older revisions point to. If the number now holds something
            // else (a typed dictionary), only its superseded copies go.
            let current = infoRef?.num
            let rootNum = doc.trailer["Root"]?.ref?.num
            for old in Set(doc.trailers.dropFirst().compactMap { $0["Info"]?.ref?.num }).sorted()
            where old != current && old != rootNum {
                dropped += references(in: try blankHistory(old, all: isStale(old) { $0["Type"] == nil }))
            }
            // Info dictionaries that older trailers hold directly.
            for t in doc.trailers.dropFirst() {
                guard case .dict(let direct)? = t["Info"] else { continue }
                guard let region = fit(Array("<<>>".utf8), into: direct.range) else {
                    throw MetadataError.unsupportedStructure(detail: "PDF Info dictionary cannot be cleared")
                }
                out.replaceSubrange(direct.range, with: region)
                dropped += references(in: [.dict(direct)])
            }

            // Indirect values the removed entries and every cleared Info copy used. Follow the live object
            // graph (including compressed objects), not textual "N G R" matches: values still used in the
            // document or another Info field keep their current copy and lose only older ones.
            let former = Set(dropped).subtracting([current, rootNum].compactMap { $0 })
            if !former.isEmpty {
                var roots: [Int] = []
                for item in doc.trailer.entries where item.key != "Info" { PDFCompactor.collect(item.value, into: &roots) }
                for entry in entries { PDFCompactor.collect(entry.value, into: &roots) }
                let live = try PDFCompactor.reachable(from: roots, in: doc)
                for num in former.sorted() {
                    try blankHistory(num, all: !live.contains(num))
                }
            }
        }

        // XMP packet
        if let packet = xmp {
            guard let rootRef = doc.trailer["Root"]?.ref, let root = try doc.value(rootRef.num)?.dict else {
                throw MetadataError.malformed(detail: "PDF has no document catalog")
            }
            if let metaRef = root["Metadata"]?.ref, let meta = try doc.object(metaRef.num) {
                let content = packet.isEmpty ? emptyPacket : packet
                let filtered = meta.value.dict?["Filter"].map { $0 != .null && $0 != .array([]) } ?? false
                if let data = meta.stream, !filtered, let fitted = fitPacket(content, length: data.count) {
                    out.replaceSubrange(data, with: fitted)
                } else {
                    appended.append((meta.num, meta.gen, streamBody(content)))
                    try blank(meta)
                }
                try blankHistory(meta.num, all: false)
            } else if !packet.isEmpty {
                let num = nextNum
                nextNum += 1
                appended.append((num, 0, streamBody(packet)))
                var items = root.entries.filter { $0.key != "Metadata" }.map { ($0.rawKey, $0.rawValue) }
                items.append((Array("/Metadata".utf8), Array("\(num) 0 R".utf8)))
                let rootBytes = PDFWriter.dictionary(items)
                if let obj = try doc.object(rootRef.num), let region = fit(rootBytes, into: obj.body) {
                    out.replaceSubrange(obj.body, with: region)
                } else {
                    appended.append((rootRef.num, rootRef.gen, rootBytes))
                }
            }

            // XMP packets that only older catalogs point to.
            let currentMeta = root["Metadata"]?.ref?.num
            var older = Set<Int>()
            for catalog in Set(doc.trailers.compactMap { $0["Root"]?.ref?.num }) {
                for copy in try doc.storedCopies(of: catalog) {
                    if let m = copy.value.dict?["Metadata"]?.ref?.num, m != currentMeta, m != rootRef.num { older.insert(m) }
                }
            }
            for m in older.sorted() {
                try blankHistory(m, all: isStale(m) { $0["Type"] == .name("Metadata") })
            }
        }

        for (stream, numbers) in streamRemovals.sorted(by: { $0.key < $1.key }) {
            try blankCompressed(numbers, in: stream)
        }

        if !appended.isEmpty {
            try appendUpdate(&out, doc: doc, objects: appended, trailerOverrides: trailerOverrides, size: max(nextNum, doc.size))
        }
        return out
    }

    /// An empty value of the same kind as the serialized `value`, for clearing it inside an object stream.
    private static func emptyValue(like value: ArraySlice<UInt8>) -> [UInt8] {
        let text = value.drop(while: PDFParser.isWhite)
        if text.starts(with: Array("<<".utf8)) { return Array("<<>>".utf8) }
        if text.first == 0x5B { return Array("[]".utf8) }
        return Array("()".utf8)
    }

    private static func infoValue(_ text: String, key: String, old: PDFValue?) throws -> PDFValue {
        var oldIsDate = false
        if case .string(let s)? = old, s.starts(with: Array("D:".utf8)) { oldIsDate = true }
        if dateKeys.contains(key) || oldIsDate {
            guard let d = pdfDate(text) else { throw MetadataError.invalidDate(field: tagName(forKey: key)) }
            return .string(Array(d.utf8))
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if key == "Trapped" { return .name(trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed) }
        switch old {
        case .name?: return .name(trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed)
        case .bool?:
            if ["true", "false"].contains(trimmed.lowercased()) { return .bool(trimmed.lowercased() == "true") }
        case .number?:
            if Double(trimmed) != nil { return .number(trimmed) }
        case .array?:
            return .array(text.components(separatedBy: ", ").map { .string(PDFWriter.text($0)) })
        default: break
        }
        if key == "AAPL:Keywords" { return .array(text.components(separatedBy: ", ").map { .string(PDFWriter.text($0)) }) }
        return .string(PDFWriter.text(text))
    }

    /// "2020-01-02 03:04:05+08:00" (or ExifTool's colon form) as a PDF date "D:20200102030405+08'00'".
    static func pdfDate(_ text: String) -> String? {
        let re = try? NSRegularExpression(
            pattern: "^\\s*(\\d{4})[-:](\\d{2})[-:](\\d{2})(?:[ T](\\d{2}):(\\d{2})(?::(\\d{2}))?(?:\\.\\d+)?)?\\s*(Z|[+-]\\d{2}:?\\d{2})?\\s*$")
        let ns = text as NSString
        guard let m = re?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func part(_ k: Int) -> String? { m.range(at: k).location == NSNotFound ? nil : ns.substring(with: m.range(at: k)) }
        guard let year = part(1), let month = part(2), let day = part(3) else { return nil }
        var out = "D:\(year)\(month)\(day)"
        if let h = part(4), let mi = part(5) { out += h + mi + (part(6) ?? "00") }
        if let tz = part(7) {
            if tz == "Z" {
                out += "Z"
            } else {
                let digits = tz.replacingOccurrences(of: ":", with: "")
                out += "\(digits.prefix(3))'\(digits.dropFirst(3))'"
            }
        }
        return out
    }

    // MARK: XMP

    private static let emptyPacket = Array("""
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"/>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """.utf8)

    /// Resizes the packet's padding so it fills exactly `length` bytes, as XMP padding is meant for.
    static func fitPacket(_ packet: [UInt8], length: Int) -> [UInt8]? {
        let marker = Array("<?xpacket end=".utf8)
        guard let m = PDFFile.findLast(marker, in: packet, within: packet.count) else {
            return packet.count <= length ? packet + [UInt8](repeating: 0x20, count: length - packet.count) : nil
        }
        var coreEnd = m
        while coreEnd > 0, PDFParser.isWhite(packet[coreEnd - 1]) { coreEnd -= 1 }
        let core = packet[..<coreEnd], tail = packet[m...]
        let room = length - core.count - tail.count
        guard room >= 1 else { return nil }
        var pad: [UInt8] = [10]
        while pad.count < room { pad += [UInt8](repeating: 0x20, count: 99) + [10] }
        pad = Array(pad.prefix(room))
        if room > 1 { pad[room - 1] = 10 }
        return Array(core) + pad + Array(tail)
    }

    private static func streamBody(_ data: [UInt8]) -> [UInt8] {
        PDFWriter.dictionary([
            (Array("/Type".utf8), Array("/Metadata".utf8)),
            (Array("/Subtype".utf8), Array("/XML".utf8)),
            (Array("/Length".utf8), Array("\(data.count)".utf8)),
        ]) + Array("\nstream\n".utf8) + data + Array("\nendstream".utf8)
    }

    // MARK: Incremental update

    private static func appendUpdate(
        _ out: inout [UInt8], doc: PDFFile, objects: [(num: Int, gen: Int, body: [UInt8])],
        trailerOverrides: [(key: String, value: [UInt8])], size: Int
    ) throws {
        guard Set(objects.map(\.num)).count == objects.count, !objects.contains(where: { $0.num == size }) else {
            throw MetadataError.malformed(detail: "Ambiguous PDF object numbers")
        }
        if let last = out.last, last != 10, last != 13 { out.append(10) }
        var placed: [(num: Int, gen: Int, offset: Int)] = []
        for o in objects.sorted(by: { $0.num < $1.num }) {
            placed.append((o.num, o.gen, out.count - doc.base))
            out += Array("\(o.num) \(o.gen) obj\n".utf8) + o.body + Array("\nendobj\n".utf8)
        }

        let excluded: Set<String> = doc.usesXRefStreams
            ? ["Prev", "XRefStm", "Size", "Type", "W", "Index", "Filter", "DecodeParms", "Length", "DL", "F", "FFilter", "FDecodeParms"]
            : ["Prev", "XRefStm", "Size"]
        var items = doc.trailer.entries.filter { !excluded.contains($0.key) }.map { (key: $0.key, raw: ($0.rawKey, $0.rawValue)) }
        for o in trailerOverrides {
            let pair = (PDFWriter.name(o.key), o.value)
            if let i = items.firstIndex(where: { $0.key == o.key }) { items[i].raw = pair } else { items.append((o.key, pair)) }
        }
        let copied = items.map(\.raw)

        func groups(_ nums: [Int]) -> [(start: Int, count: Int)] {
            var result: [(Int, Int)] = []
            for n in nums.sorted() {
                if let last = result.last, last.0 + last.1 == n { result[result.count - 1].1 += 1 } else { result.append((n, 1)) }
            }
            return result
        }

        if !doc.usesXRefStreams {
            let xrefOffset = out.count - doc.base
            var table = "xref\n"
            let byNum = Dictionary(uniqueKeysWithValues: placed.map { ($0.num, $0) })
            for g in groups(placed.map(\.num)) {
                table += "\(g.start) \(g.count)\n"
                for n in g.start..<(g.start + g.count) {
                    guard let row = byNum[n] else { throw MetadataError.malformed(detail: "Missing PDF offset") }
                    table += String(format: "%010d %05d n \n", row.offset, row.gen)
                }
            }
            out += Array(table.utf8) + Array("trailer\n".utf8)
            out += PDFWriter.dictionary(
                [(Array("/Size".utf8), Array("\(size)".utf8))] + copied
                    + [(Array("/Prev".utf8), Array("\(doc.startxref)".utf8))])
            out += Array("\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8)
        } else {
            let xrefNum = size
            let xrefOffset = out.count - doc.base
            let rows = placed + [(xrefNum, 0, xrefOffset)]
            let width = (rows.map(\.offset).max() ?? 0) > 0xFFFF_FFFF ? 8 : 4
            var data: [UInt8] = []
            let byNum = Dictionary(uniqueKeysWithValues: rows.map { ($0.num, $0) })
            let grouped = groups(rows.map(\.num))
            for g in grouped {
                for n in g.start..<(g.start + g.count) {
                    guard let r = byNum[n] else { throw MetadataError.malformed(detail: "Missing PDF offset") }
                    data.append(1)
                    for k in stride(from: width - 1, through: 0, by: -1) { data.append(UInt8(truncatingIfNeeded: r.offset >> (8 * k))) }
                    data += [UInt8(truncatingIfNeeded: r.gen >> 8), UInt8(truncatingIfNeeded: r.gen)]
                }
            }
            let index = grouped.map { "\($0.start) \($0.count)" }.joined(separator: " ")
            let dict = PDFWriter.dictionary(
                [
                    (Array("/Type".utf8), Array("/XRef".utf8)),
                    (Array("/Size".utf8), Array("\(size + 1)".utf8)),
                    (Array("/W".utf8), Array("[1 \(width) 2]".utf8)),
                    (Array("/Index".utf8), Array("[\(index)]".utf8)),
                ] + copied + [
                    (Array("/Prev".utf8), Array("\(doc.startxref)".utf8)),
                    (Array("/Length".utf8), Array("\(data.count)".utf8)),
                ])
            out += Array("\(xrefNum) 0 obj\n".utf8) + dict + Array("\nstream\n".utf8) + data
            out += Array("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8)
        }
    }

    // MARK: ExifTool fallback

    /// Blanks the comments ExifTool puts around its PDF updates, keeping every byte offset.
    static func scrubExifToolMarkers(_ bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        for marker in ["%BeginExifToolUpdate", "%EndExifToolUpdate"] {
            let needle = Array(marker.utf8)
            var from = 0
            while let k = PDFFile.find(needle, in: out, from: from, limit: out.count) {
                var end = k + needle.count
                while end < out.count, out[end] == 0x20 || (0x30...0x39).contains(out[end]) { end += 1 }
                out.replaceSubrange(k..<end, with: [UInt8](repeating: 0x20, count: end - k))
                from = end
            }
        }
        return out
    }
}
