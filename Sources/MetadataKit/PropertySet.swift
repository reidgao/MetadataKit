import Foundation

/// An OLE property set (the payload of the SummaryInformation streams). Properties that are not
/// edited keep their original bytes, including padding and the string encoding they were saved in.
struct PropertySet {
    struct Property {
        var id: Int
        var raw: [UInt8]
        var type: Int { raw.u32(0) & 0xFFFF }
    }

    struct Section {
        var fmtid: [UInt8]
        var properties: [Property]
    }

    enum Kind { case string, int, real, bool, date, duration }

    /// Most property sets hold a few dozen properties; anything past this is treated as damaged.
    static let maxProperties = 4096

    private static let epochOffset = 11_644_473_600.0
    private static let userDefined: [UInt8] = [
        0x05, 0xD5, 0xCD, 0xD5, 0x9C, 0x2E, 0x1B, 0x10, 0x93, 0x97, 0x08, 0x00, 0x2B, 0x2C, 0xF9, 0xAE,
    ]

    private var header: [UInt8]
    private(set) var sections: [Section] = []
    private var trailing: [UInt8] = []

    init(bytes: [UInt8]) throws {
        guard bytes.count >= 28, bytes.u16(0) == 0xFFFE else { throw MetadataError.malformed(detail: "Corrupt property set") }
        header = Array(bytes[0..<24])
        let count = bytes.u32(24)
        guard count >= 1, count <= 8, bytes.count >= 28 + 20 * count else { throw MetadataError.malformed(detail: "Corrupt property set") }

        var end = 28 + 20 * count
        for k in 0..<count {
            let fmtid = bytes.slice(28 + 20 * k, 16)
            let base = bytes.u32(28 + 20 * k + 16)
            let size = bytes.u32(base)
            let n = bytes.u32(base + 4)
            guard n <= Self.maxProperties, base + size <= bytes.count, size >= 8 + 8 * n else {
                throw MetadataError.malformed(detail: "Corrupt property set")
            }
            let entries = (0..<n).map { (id: bytes.u32(base + 8 + 8 * $0), offset: bytes.u32(base + 12 + 8 * $0)) }
            let lengths = try Self.valueLengths(entries.map(\.offset), tableEnd: 8 + 8 * n, size: size)
            let props = zip(entries, lengths).map { e, length in Property(id: e.id, raw: bytes.slice(base + e.offset, length)) }
            sections.append(Section(fmtid: fmtid, properties: props))
            end = max(end, base + size)
        }
        trailing = Array(bytes.dropFirst(end))
    }

    /// The byte length of each value, in table order: from its offset to the next offset (or the end of
    /// the section). Values must lie after the table and must not share an offset, so together they
    /// never copy more than the section holds.
    private static func valueLengths(_ offsets: [Int], tableEnd: Int, size: Int) throws -> [Int] {
        let order = offsets.indices.sorted { offsets[$0] < offsets[$1] }
        var lengths = [Int](repeating: 0, count: offsets.count)
        for (rank, index) in order.enumerated() {
            let start = offsets[index]
            let end = rank + 1 < order.count ? offsets[order[rank + 1]] : size
            guard start >= tableEnd, start < end else { throw MetadataError.malformed(detail: "Corrupt property set") }
            lengths[index] = end - start
        }
        return lengths
    }

    // MARK: Reading

    func property(_ s: Int, _ id: Int) -> Property? {
        guard sections.indices.contains(s) else { return nil }
        return sections[s].properties.first { $0.id == id }
    }

    var hasUserSection: Bool { sections.count > 1 && sections[1].fmtid == Self.userDefined }

    func codepage(_ s: Int) -> Int {
        if let p = property(s, 1), p.type == 0x02 { return p.raw.u16(4) }
        return s == 0 ? 1252 : codepage(0)
    }

    private func encoding(_ s: Int) -> String.Encoding? {
        let cp = codepage(s)
        if cp == 65001 { return .utf8 }
        let cf = CFStringConvertWindowsCodepageToEncoding(UInt32(cp))
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    private func decode(_ data: [UInt8], _ s: Int) -> String {
        if codepage(s) == 1200 {
            // MS-OLEPS 2.5: with CP_WINUNICODE, 8-bit strings are UTF-16LE.
            let units = stride(from: 0, to: data.count - 1, by: 2).map { UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8 }
            return String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
        }
        var d = data
        if let z = d.firstIndex(of: 0) { d = Array(d[..<z]) }
        return String(data: Data(d), encoding: encoding(s) ?? .isoLatin1) ?? ""
    }

    private func encode(_ text: String, _ s: Int, label: String) throws -> [UInt8] {
        if codepage(s) == 1200 {
            var out: [UInt8] = []
            for u in Array(text.utf16) + [0] { out.append16(Int(u)) }
            return out
        }
        guard let enc = encoding(s), let data = text.data(using: enc, allowLossyConversion: false) else {
            throw MetadataError.unencodable(field: label, codePage: codepage(s))
        }
        return [UInt8](data) + [0]
    }

    /// Text for display and whether the value can be edited as text.
    func describe(_ s: Int, _ p: Property) -> (text: String, editable: Bool) {
        let t = p.raw.u32(0)
        let base = t & 0x0FFF
        if t & 0x1000 != 0 { return (vectorText(s, p, base) ?? "(\(p.raw.count) bytes)", false) }
        switch base {
        case 0x02: return (String(Int16(truncatingIfNeeded: p.raw.u16(4))), true)
        case 0x12: return (String(p.raw.u16(4)), true)
        case 0x03: return (String(Int32(truncatingIfNeeded: p.raw.u32(4))), true)
        case 0x13: return (String(p.raw.u32(4)), true)
        case 0x14: return (String(Int64(bitPattern: p.raw.u64(4))), true)
        case 0x15: return (String(p.raw.u64(4)), true)
        case 0x04: return (String(Float(bitPattern: UInt32(p.raw.u32(4)))), true)
        case 0x05: return (String(Double(bitPattern: p.raw.u64(4))), true)
        case 0x0B: return (p.raw.u16(4) != 0 ? "true" : "false", true)
        case 0x1E: return (decode(p.raw.slice(8, p.raw.u32(4)), s), true)
        case 0x1F:
            let units = (0..<min(p.raw.u32(4), max(0, (p.raw.count - 8) / 2))).map { UInt16(p.raw.u16(8 + 2 * $0)) }
            return (String(decoding: units.prefix { $0 != 0 }, as: UTF16.self), true)
        case 0x40:
            let ft = p.raw.u64(4)
            return (ft == 0 ? "" : DateText.display(Date(timeIntervalSince1970: Double(ft) / 10_000_000 - Self.epochOffset)), true)
        case 0x41, 0x47: return ("(Binary data \(max(0, p.raw.count - 8)) bytes)", false)
        default: return ("(\(p.raw.count) bytes)", false)
        }
    }

    func filetimeTicks(_ s: Int, _ id: Int) -> UInt64? {
        guard let p = property(s, id), p.type == 0x40 else { return nil }
        return p.raw.u64(4)
    }

    private func vectorText(_ s: Int, _ p: Property, _ base: Int) -> String? {
        // The spec pads elements to 4 bytes, but some writers do not; take whichever reading fits.
        for padded in [true, false] {
            if let r = vectorText(s, p, base, padded: padded) { return r }
        }
        return nil
    }

    private func vectorText(_ s: Int, _ p: Property, _ base: Int, padded: Bool) -> String? {
        let count = p.raw.u32(4)
        guard count < 100_000 else { return nil }
        var o = 8
        var items: [String] = []
        func align() { if padded { o = (o + 3) & ~3 } }
        func string(wide: Bool) -> String? {
            let len = p.raw.u32(o)
            let size = wide ? len * 2 : len
            guard o + 4 + size <= p.raw.count else { return nil }
            let data = p.raw.slice(o + 4, size)
            o += 4 + size
            align()
            if wide { return String(decoding: (0..<len).map { UInt16(data.u16(2 * $0)) }.prefix { $0 != 0 }, as: UTF16.self) }
            return decode(data, s)
        }
        for _ in 0..<count {
            guard o + 4 <= p.raw.count else { return nil }
            switch base {
            case 0x1E: guard let v = string(wide: false) else { return nil }; items.append(v)
            case 0x1F: guard let v = string(wide: true) else { return nil }; items.append(v)
            case 0x0C:
                let t = p.raw.u32(o) & 0xFFFF
                o += 4
                switch t {
                case 0x1E: guard let v = string(wide: false) else { return nil }; items.append(v)
                case 0x1F: guard let v = string(wide: true) else { return nil }; items.append(v)
                case 0x03: items.append(String(Int32(truncatingIfNeeded: p.raw.u32(o)))); o += 4
                default: return nil
                }
            case 0x03: items.append(String(Int32(truncatingIfNeeded: p.raw.u32(o)))); o += 4
            default: return nil
            }
        }
        guard o <= p.raw.count, p.raw.count - o < 4 else { return nil }
        return items.joined(separator: ", ")
    }

    // MARK: Custom properties

    func customProperties() -> [(id: Int, name: String)] {
        guard hasUserSection, let d = property(1, 0) else { return [] }
        let wide = codepage(1) == 1200
        let count = d.raw.u32(0)
        var o = 4
        var out: [(Int, String)] = []
        for _ in 0..<min(count, d.raw.count / 8) {
            guard o + 8 <= d.raw.count else { break }
            let id = d.raw.u32(o), len = d.raw.u32(o + 4)
            let size = wide ? len * 2 : len
            guard o + 8 + size <= d.raw.count else { break }
            let data = d.raw.slice(o + 8, size)
            let name = wide ? String(decoding: (0..<len).map { UInt16(data.u16(2 * $0)) }.prefix { $0 != 0 }, as: UTF16.self) : decode(data, 1)
            out.append((id, name))
            o += 8 + size
            if wide { o = (o + 3) & ~3 }
        }
        return out
    }

    // MARK: Editing

    mutating func setString(_ s: Int, _ id: Int, _ value: String, label: String) throws {
        let existing = property(s, id)
        let wide = existing.map { $0.type == 0x1F } ?? (codepage(s) == 1200)
        var body: [UInt8] = []
        if wide {
            let units = Array(value.utf16) + [0]
            body.append32(0x1F)
            body.append32(units.count)
            for u in units { body.append16(Int(u)) }
        } else {
            let data = try encode(value, s, label: label)
            body.append32(0x1E)
            body.append32(data.count)
            body += data
        }
        while body.count % 4 != 0 { body.append(0) }
        set(s, id, body)
    }

    /// Sets a scalar property from text, keeping its stored type (or `kind` when it does not exist yet).
    mutating func setValue(_ s: Int, _ id: Int, _ text: String, kind: Kind?, label: String) throws {
        let existing = property(s, id)
        let created = kind.map { k -> Int in
            switch k {
            case .string: 0x1E
            case .int: 0x03
            case .real: 0x05
            case .bool: 0x0B
            case .date, .duration: 0x40
            }
        }
        guard let type = existing.map({ $0.type & 0x0FFF }) ?? created, (existing?.type ?? 0) & 0x1000 == 0 else {
            throw MetadataError.notEditable(field: label)
        }
        let bad = MetadataError.invalidValue(field: label)
        var body: [UInt8] = []
        body.append32(type)
        switch type {
        case 0x1E, 0x1F:
            return try setString(s, id, text, label: label)
        case 0x02, 0x12, 0x03, 0x13, 0x14, 0x15, 0x10, 0x11:
            let t = text.trimmingCharacters(in: .whitespaces)
            switch type {
            case 0x14: guard let v = Int64(t) else { throw bad }; body.append64(UInt64(bitPattern: v))
            case 0x15: guard let v = UInt64(t) else { throw bad }; body.append64(v)
            case 0x02: guard let v = Int16(t) else { throw bad }; body.append16(Int(v) & 0xFFFF)
            case 0x12: guard let v = UInt16(t) else { throw bad }; body.append16(Int(v))
            case 0x03: guard let v = Int32(t) else { throw bad }; body.append32(Int(v) & 0xFFFF_FFFF)
            case 0x13: guard let v = UInt32(t) else { throw bad }; body.append32(Int(v))
            default: throw MetadataError.notEditable(field: label)
            }
        case 0x04:
            guard let v = Float(text.trimmingCharacters(in: .whitespaces)) else { throw bad }
            body.append32(Int(v.bitPattern))
        case 0x05:
            guard let v = Double(text.trimmingCharacters(in: .whitespaces)) else { throw bad }
            body.append64(v.bitPattern)
        case 0x0B:
            switch text.lowercased().trimmingCharacters(in: .whitespaces) {
            case "true", "yes", "1": body.append16(0xFFFF)
            case "false", "no", "0": body.append16(0)
            default: throw bad
            }
        case 0x40:
            let ticks: Double
            if kind == .duration {
                guard let minutes = Double(text.trimmingCharacters(in: .whitespaces)) else { throw bad }
                ticks = minutes * 60 * 10_000_000
            } else {
                guard let d = DateText.parse(text) else { throw bad }
                ticks = (d.timeIntervalSince1970 + Self.epochOffset) * 10_000_000
            }
            guard ticks.isFinite, ticks >= 0, ticks < 1.8e19 else { throw bad }
            body.append64(UInt64(ticks))
        default:
            throw MetadataError.notEditable(field: label)
        }
        while body.count % 4 != 0 { body.append(0) }
        set(s, id, body)
    }

    mutating func remove(_ s: Int, _ id: Int) {
        guard sections.indices.contains(s) else { return }
        sections[s].properties.removeAll { $0.id == id }
    }

    mutating func setCustom(name: String, value: String) throws {
        ensureUserSection()
        var entries = customProperties()
        let id: Int
        if let e = entries.first(where: { $0.name == name }) {
            id = e.id
        } else {
            id = max(1, entries.map(\.id).max() ?? 1) + 1
            entries.append((id, name))
            try writeDictionary(entries)
        }
        if property(1, id) != nil {
            try setValue(1, id, value, kind: nil, label: name)
        } else {
            try setString(1, id, value, label: name)
        }
    }

    mutating func removeCustom(name: String) throws {
        let entries = customProperties()
        guard let e = entries.first(where: { $0.name == name }) else { return }
        remove(1, e.id)
        try writeDictionary(entries.filter { $0.id != e.id })
    }

    private mutating func ensureUserSection() {
        guard !hasUserSection else { return }
        var cp: [UInt8] = []
        cp.append32(0x02)
        cp.append16(codepage(0))
        cp.append16(0)
        sections.insert(
            Section(fmtid: Self.userDefined, properties: [Property(id: 0, raw: [0, 0, 0, 0]), Property(id: 1, raw: cp)]), at: 1)
    }

    private mutating func writeDictionary(_ entries: [(id: Int, name: String)]) throws {
        let wide = codepage(1) == 1200
        var raw: [UInt8] = []
        raw.append32(entries.count)
        for e in entries {
            raw.append32(e.id)
            if wide {
                let units = Array(e.name.utf16) + [0]
                raw.append32(units.count)
                for u in units { raw.append16(Int(u)) }
                while raw.count % 4 != 0 { raw.append(0) }
            } else {
                let data = try encode(e.name, 1, label: e.name)
                raw.append32(data.count)
                raw += data
            }
        }
        while raw.count % 4 != 0 { raw.append(0) }
        set(1, 0, raw)
    }

    private mutating func set(_ s: Int, _ id: Int, _ raw: [UInt8]) {
        if let i = sections[s].properties.firstIndex(where: { $0.id == id }) {
            sections[s].properties[i].raw = raw
        } else {
            sections[s].properties.append(Property(id: id, raw: raw))
            sections[s].properties.sort { $0.id < $1.id }
        }
    }

    // MARK: Writing

    func serialized() -> [UInt8] {
        var out = header
        out.append32(sections.count)
        var offset = 28 + 20 * sections.count
        var table: [UInt8] = []
        var bodies: [[UInt8]] = []
        for s in sections {
            var body: [UInt8] = []
            body.append32(0)
            body.append32(s.properties.count)
            var cursor = 8 + 8 * s.properties.count
            var values: [UInt8] = []
            for p in s.properties {
                body.append32(p.id)
                body.append32(cursor)
                values += p.raw
                cursor += p.raw.count
            }
            body += values
            body.put32(body.count, at: 0)
            table += s.fmtid
            table.append32(offset)
            offset += body.count
            bodies.append(body)
        }
        out += table
        for b in bodies { out += b }
        return out + trailing
    }
}
