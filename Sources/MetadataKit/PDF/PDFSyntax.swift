import Compression
import Foundation

indirect enum PDFValue: Equatable {
    case null
    case bool(Bool)
    case number(String)
    case string([UInt8])
    case name(String)
    case array([PDFValue])
    case dict(PDFDict)
    case ref(Int, Int)

    var dict: PDFDict? { if case .dict(let d) = self { d } else { nil } }
    var ref: (num: Int, gen: Int)? { if case .ref(let n, let g) = self { (n, g) } else { nil } }
    var int: Int? { if case .number(let s) = self { Int(s) } else { nil } }
}

struct PDFDict: Equatable {
    struct Entry: Equatable {
        var key: String
        var value: PDFValue
        /// Exact source bytes of the key (with its slash) and of the value.
        var rawKey: [UInt8]
        var rawValue: [UInt8]
        /// Where the entry sits in the parsed bytes; nil for entries created here.
        var keyStart: Int?
        var valueRange: Range<Int>?
    }

    var entries: [Entry] = []
    /// From `<<` to just after `>>` in the parsed bytes.
    var range: Range<Int> = 0..<0

    subscript(_ key: String) -> PDFValue? { entries.first { $0.key == key }?.value }
}

/// A tokenizer and object parser for PDF syntax (ISO 32000 §7.2–7.3).
struct PDFParser {
    let b: [UInt8]
    var i: Int

    init(_ bytes: [UInt8], at index: Int = 0) {
        b = bytes
        i = index
    }

    static func isWhite(_ c: UInt8) -> Bool { c == 0 || c == 9 || c == 10 || c == 12 || c == 13 || c == 32 }

    static func isDelimiter(_ c: UInt8) -> Bool {
        switch c {
        case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25: true
        default: false
        }
    }

    static func isRegular(_ c: UInt8) -> Bool { !isWhite(c) && !isDelimiter(c) }

    mutating func skipWhitespace() {
        while i < b.count {
            if Self.isWhite(b[i]) {
                i += 1
            } else if b[i] == 0x25 {
                while i < b.count, b[i] != 10, b[i] != 13 { i += 1 }
            } else {
                break
            }
        }
    }

    /// Reads a run of regular characters, returning it with its start index.
    mutating func token() -> (text: String, start: Int)? {
        skipWhitespace()
        let start = i
        while i < b.count, Self.isRegular(b[i]) { i += 1 }
        return start == i ? nil : (String(decoding: b[start..<i], as: UTF8.self), start)
    }

    mutating func integer() -> Int? {
        let saved = i
        if let t = token(), let n = Int(t.text) { return n }
        i = saved
        return nil
    }

    mutating func expect(_ keyword: String) -> Bool {
        let saved = i
        if token()?.text == keyword { return true }
        i = saved
        return false
    }

    mutating func value(depth: Int = 0) throws -> PDFValue {
        guard depth < 100 else { throw MetadataError.malformed(detail: "PDF nesting too deep") }
        skipWhitespace()
        guard i < b.count else { throw MetadataError.malformed(detail: "Unexpected end of PDF") }
        switch b[i] {
        case 0x2F:
            return .name(name())
        case 0x28:
            return .string(try literalString())
        case 0x3C:
            if i + 1 < b.count, b[i + 1] == 0x3C { return .dict(try dictionary(depth: depth)) }
            return .string(try hexString())
        case 0x5B:
            i += 1
            var items: [PDFValue] = []
            while true {
                skipWhitespace()
                guard i < b.count else { throw MetadataError.malformed(detail: "Unterminated PDF array") }
                if b[i] == 0x5D { i += 1; return .array(items) }
                items.append(try value(depth: depth + 1))
            }
        default:
            guard let t = token() else { throw MetadataError.malformed(detail: "Unexpected PDF character") }
            switch t.text {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            default: break
            }
            guard Double(t.text) != nil || t.text.allSatisfy({ "+-.0123456789".contains($0) }) else {
                throw MetadataError.malformed(detail: "Unexpected PDF keyword \(t.text)")
            }
            if let num = Int(t.text), num >= 0 {
                let saved = i
                if let gen = integer(), gen >= 0, expect("R") { return .ref(num, gen) }
                i = saved
            }
            return .number(t.text)
        }
    }

    mutating func dictionary(depth: Int = 0) throws -> PDFDict {
        let start = i
        i += 2
        var dict = PDFDict()
        while true {
            skipWhitespace()
            guard i < b.count else { throw MetadataError.malformed(detail: "Unterminated PDF dictionary") }
            if b[i] == 0x3E {
                guard i + 1 < b.count, b[i + 1] == 0x3E else { throw MetadataError.malformed(detail: "Malformed PDF dictionary") }
                i += 2
                dict.range = start..<i
                return dict
            }
            guard b[i] == 0x2F else { throw MetadataError.malformed(detail: "Malformed PDF dictionary key") }
            let keyStart = i
            let key = name()
            let rawKey = Array(b[keyStart..<i])
            skipWhitespace()
            let valueStart = i
            let v = try value(depth: depth + 1)
            dict.entries.append(.init(
                key: key, value: v, rawKey: rawKey, rawValue: Array(b[valueStart..<i]), keyStart: keyStart, valueRange: valueStart..<i))
        }
    }

    private mutating func name() -> String {
        i += 1
        var out: [UInt8] = []
        while i < b.count, Self.isRegular(b[i]) {
            if b[i] == 0x23, i + 2 < b.count, let h = UInt8(String(decoding: b[i + 1...i + 2], as: UTF8.self), radix: 16) {
                out.append(h)
                i += 3
            } else {
                out.append(b[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func literalString() throws -> [UInt8] {
        i += 1
        var depth = 1
        var out: [UInt8] = []
        while i < b.count {
            let c = b[i]
            i += 1
            switch c {
            case 0x5C:
                guard i < b.count else { break }
                let e = b[i]
                i += 1
                switch e {
                case 0x6E: out.append(10)
                case 0x72: out.append(13)
                case 0x74: out.append(9)
                case 0x62: out.append(8)
                case 0x66: out.append(12)
                case 0x0D: if i < b.count, b[i] == 0x0A { i += 1 }
                case 0x0A: break
                case 0x30...0x37:
                    var v = Int(e - 0x30)
                    for _ in 0..<2 where i < b.count && (0x30...0x37).contains(b[i]) {
                        v = v * 8 + Int(b[i] - 0x30)
                        i += 1
                    }
                    out.append(UInt8(truncatingIfNeeded: v))
                default: out.append(e)
                }
            case 0x28:
                depth += 1
                out.append(c)
            case 0x29:
                depth -= 1
                if depth == 0 { return out }
                out.append(c)
            default:
                out.append(c)
            }
        }
        throw MetadataError.malformed(detail: "Unterminated PDF string")
    }

    private mutating func hexString() throws -> [UInt8] {
        i += 1
        var digits: [UInt8] = []
        while i < b.count, b[i] != 0x3E {
            if !Self.isWhite(b[i]) { digits.append(b[i]) }
            i += 1
        }
        guard i < b.count else { throw MetadataError.malformed(detail: "Unterminated PDF hex string") }
        i += 1
        if digits.count % 2 == 1 { digits.append(0x30) }
        var out: [UInt8] = []
        for k in stride(from: 0, to: digits.count, by: 2) {
            guard let v = UInt8(String(decoding: digits[k...k + 1], as: UTF8.self), radix: 16) else {
                throw MetadataError.malformed(detail: "Malformed PDF hex string")
            }
            out.append(v)
        }
        return out
    }
}

/// Serializes PDF values for the objects this package writes.
enum PDFWriter {
    static func bytes(_ v: PDFValue) -> [UInt8] {
        switch v {
        case .null: return Array("null".utf8)
        case .bool(let x): return Array((x ? "true" : "false").utf8)
        case .number(let s): return Array(s.utf8)
        case .string(let s): return string(s)
        case .name(let n): return name(n)
        case .ref(let n, let g): return Array("\(n) \(g) R".utf8)
        case .array(let items):
            var out: [UInt8] = [0x5B]
            for (k, item) in items.enumerated() {
                if k > 0 { out.append(0x20) }
                out += bytes(item)
            }
            return out + [0x5D]
        case .dict(let d):
            return dictionary(d.entries.map { ($0.rawKey, $0.rawValue) })
        }
    }

    static func dictionary(_ items: [(key: [UInt8], value: [UInt8])]) -> [UInt8] {
        var out = Array("<<".utf8)
        for (key, value) in items {
            out += key
            if let f = value.first, PDFParser.isRegular(f) { out.append(0x20) }
            out += value
        }
        return out + Array(">>".utf8)
    }

    /// `original` (parsed from `source`) edited into `entries` by splicing: untouched entries and
    /// the whitespace around them stay byte for byte, removed ones disappear with their leading
    /// whitespace, and new ones are added before `>>` using the dictionary's own separator.
    static func splice(_ source: [UInt8], original: PDFDict, entries: [PDFDict.Entry]) -> [UInt8] {
        var out: [UInt8] = []
        var cursor = original.range.lowerBound
        for o in original.entries {
            guard let keyStart = o.keyStart, let valueRange = o.valueRange else { continue }
            if let kept = entries.first(where: { $0.keyStart == keyStart }) {
                guard kept.rawValue != o.rawValue else { continue }
                out += source[cursor..<valueRange.lowerBound]
                if let f = kept.rawValue.first, PDFParser.isRegular(f), PDFParser.isRegular(source[valueRange.lowerBound - 1]) {
                    out.append(0x20)
                }
                out += kept.rawValue
                cursor = valueRange.upperBound
            } else {
                var cut = keyStart
                while cut > cursor, PDFParser.isWhite(source[cut - 1]) { cut -= 1 }
                out += source[cursor..<cut]
                cursor = valueRange.upperBound
            }
        }
        let close = original.range.upperBound - 2
        var tail = close
        while tail > cursor, PDFParser.isWhite(source[tail - 1]) { tail -= 1 }
        out += source[cursor..<tail]
        let separator = original.entries.first?.keyStart.map { Array(source[(original.range.lowerBound + 2)..<$0]) } ?? []
        for e in entries where e.keyStart == nil {
            out += separator + e.rawKey
            if let f = e.rawValue.first, PDFParser.isRegular(f) { out.append(0x20) }
            out += e.rawValue
        }
        return out + source[tail..<close] + Array(">>".utf8)
    }

    static func name(_ n: String) -> [UInt8] {
        var out: [UInt8] = [0x2F]
        for c in n.utf8 {
            if c < 0x21 || c > 0x7E || c == 0x23 || PDFParser.isDelimiter(c) {
                out += Array(String(format: "#%02X", c).utf8)
            } else {
                out.append(c)
            }
        }
        return out
    }

    static func string(_ s: [UInt8]) -> [UInt8] {
        if s.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            var out: [UInt8] = [0x28]
            for c in s {
                if c == 0x28 || c == 0x29 || c == 0x5C { out.append(0x5C) }
                out.append(c)
            }
            return out + [0x29]
        }
        return [0x3C] + Array(s.map { String(format: "%02X", $0) }.joined().utf8) + [0x3E]
    }

    /// Text as a PDF text string: plain bytes when ASCII, otherwise UTF-16BE with a byte order mark.
    static func text(_ s: String) -> [UInt8] {
        if s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) { return Array(s.utf8) }
        var out: [UInt8] = [0xFE, 0xFF]
        for u in s.utf16 { out += [UInt8(u >> 8), UInt8(u & 0xFF)] }
        return out
    }

    static func decodeText(_ s: [UInt8]) -> String {
        if s.starts(with: [0xFE, 0xFF]) {
            let units = stride(from: 2, to: s.count - 1, by: 2).map { UInt16(s[$0]) << 8 | UInt16(s[$0 + 1]) }
            return String(decoding: units, as: UTF16.self)
        }
        if s.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: s.dropFirst(3), as: UTF8.self) }
        return String(s.map { Character(Unicode.Scalar($0)) })
    }
}

enum Deflate {
    /// zlib-wrapped DEFLATE (FlateDecode).
    static func zlib(_ data: [UInt8]) throws -> [UInt8] {
        guard let raw = try? (Data(data) as NSData).compressed(using: .zlib) else {
            throw MetadataError.malformed(detail: "Cannot compress PDF stream")
        }
        var a: UInt32 = 1, b: UInt32 = 0
        for c in data {
            a = (a + UInt32(c)) % 65521
            b = (b + a) % 65521
        }
        let adler = b << 16 | a
        return [0x78, 0x9C] + [UInt8](raw as Data) + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: adler >> $0) }
    }
}

enum Inflate {
    /// Decodes zlib-wrapped DEFLATE data (FlateDecode), ignoring anything after the end of the stream.
    static func zlib(_ data: [UInt8], limit: Int = 64 << 20) throws -> [UInt8] {
        guard data.count >= 2, let first = data.first, first & 0x0F == 8, data[1] & 0x20 == 0 else {
            throw MetadataError.unsupportedCompression(detail: "PDF compression")
        }
        return try raw(Array(data.dropFirst(2)), limit: limit)
    }

    /// The limit applies to actual output, not just sizes declared by a container.
    static func raw(_ src: [UInt8], limit: Int = 64 << 20) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        return try src.withUnsafeBufferPointer { input in
            try buffer.withUnsafeMutableBufferPointer { chunk in
                guard let source = input.baseAddress, let target = chunk.baseAddress, !input.isEmpty else {
                    throw MetadataError.malformed(detail: "Missing compressed data")
                }
                var stream = compression_stream(dst_ptr: target, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    throw MetadataError.malformed(detail: "Cannot create decoder")
                }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = source
                stream.src_size = input.count
                var out: [UInt8] = []
                while true {
                    try Task.checkCancellation()
                    let before = stream.src_size
                    stream.dst_ptr = target
                    stream.dst_size = chunk.count
                    let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    let produced = chunk.count - stream.dst_size
                    guard produced <= limit - out.count else { throw MetadataError.tooLarge(detail: "DEFLATE output") }
                    out.append(contentsOf: chunk.prefix(produced))
                    if status == COMPRESSION_STATUS_END { return out }
                    guard status == COMPRESSION_STATUS_OK, produced > 0 || stream.src_size < before else {
                        throw MetadataError.malformed(detail: "Incomplete compressed data")
                    }
                }
            }
        }
    }

    /// Reverses PNG row predictors (DecodeParms /Predictor 10–15).
    /// The row size comes from the file, so it is checked against the data before anything is allocated.
    static func unpredict(_ data: [UInt8], columns: Int, colors: Int, bits: Int) throws -> [UInt8] {
        let bpp = max(1, colors * bits / 8)
        let (bitsPerRow, overflow) = columns.multipliedReportingOverflow(by: colors * bits)
        guard columns > 0, colors > 0, bits > 0, !overflow else { throw MetadataError.unsupportedCompression(detail: "PDF predictor") }
        guard !data.isEmpty else { return [] }
        let row = bitsPerRow / 8 + (bitsPerRow % 8 == 0 ? 0 : 1)
        guard row < data.count else { throw MetadataError.unsupportedCompression(detail: "PDF predictor row larger than its data") }
        var out: [UInt8] = []
        var prev = [UInt8](repeating: 0, count: row)
        var p = 0
        while p + 1 + row <= data.count {
            let filter = data[p]
            var cur = Array(data[(p + 1)..<(p + 1 + row)])
            for x in 0..<row {
                let a = x >= bpp ? Int(cur[x - bpp]) : 0
                let up = Int(prev[x])
                let c = x >= bpp ? Int(prev[x - bpp]) : 0
                let add: Int
                switch filter {
                case 0: add = 0
                case 1: add = a
                case 2: add = up
                case 3: add = (a + up) / 2
                case 4:
                    let pa = abs(up - c), pb = abs(a - c), pc = abs(a + up - 2 * c)
                    add = pa <= pb && pa <= pc ? a : (pb <= pc ? up : c)
                default: throw MetadataError.unsupportedCompression(detail: "PDF predictor")
                }
                cur[x] = UInt8(truncatingIfNeeded: Int(cur[x]) + add)
            }
            out += cur
            prev = cur
            p += 1 + row
        }
        return out
    }
}
