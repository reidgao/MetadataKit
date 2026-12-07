import Foundation

/// Reads the flat objects ExifTool prints, keeping key order and the exact number text.
struct OrderedJSON {
    private let b: [UInt8]
    private var i = 0

    /// Every object of the array ExifTool prints (one per file).
    static func parseObjects(_ data: Data) throws -> [[(key: String, value: String)]] {
        var p = OrderedJSON(b: [UInt8](data))
        var result: [[(key: String, value: String)]] = []
        while true {
            p.skip { $0 != UInt8(ascii: "{") }
            guard p.i < p.b.count else { return result }
            result.append(try p.object())
        }
    }

    private init(b: [UInt8]) { self.b = b }

    private mutating func skip(while f: (UInt8) -> Bool = { _ in false }) {
        while i < b.count, f(b[i]) || b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 }
    }

    private mutating func expect(_ c: Character) throws {
        skip()
        guard i < b.count, b[i] == c.asciiValue! else { throw MetadataError.unreadable(detail: "Unexpected ExifTool output") }
        i += 1
    }

    private mutating func object() throws -> [(key: String, value: String)] {
        var out: [(String, String)] = []
        try expect("{")
        skip()
        if i < b.count, b[i] == UInt8(ascii: "}") { return out }
        while true {
            skip()
            let key = try string()
            try expect(":")
            out.append((key, try value()))
            skip()
            guard i < b.count else { throw MetadataError.unreadable(detail: "Unexpected ExifTool output") }
            if b[i] == UInt8(ascii: ",") { i += 1; continue }
            try expect("}")
            return out
        }
    }

    private mutating func value() throws -> String {
        skip()
        guard i < b.count else { throw MetadataError.unreadable(detail: "Unexpected ExifTool output") }
        switch b[i] {
        case UInt8(ascii: "\""):
            return try string()
        case UInt8(ascii: "["):
            i += 1
            var items: [String] = []
            skip()
            if b[i] == UInt8(ascii: "]") { i += 1; return "" }
            while true {
                items.append(try value())
                skip()
                if b[i] == UInt8(ascii: ",") { i += 1; continue }
                try expect("]")
                return items.joined(separator: ", ")
            }
        case UInt8(ascii: "{"):
            _ = try object()
            return ""
        default:
            let start = i
            while i < b.count, ![UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x0A, 0x0D].contains(b[i]) { i += 1 }
            return String(decoding: b[start..<i], as: UTF8.self)
        }
    }

    private mutating func string() throws -> String {
        try expect("\"")
        var bytes: [UInt8] = []
        var units: [UInt16] = []
        func flush() {
            if !units.isEmpty { bytes += Array(String(decoding: units, as: UTF16.self).utf8); units = [] }
        }
        while i < b.count {
            let c = b[i]
            i += 1
            if c == UInt8(ascii: "\"") { flush(); return String(decoding: bytes, as: UTF8.self) }
            if c != UInt8(ascii: "\\") { flush(); bytes.append(c); continue }
            guard i < b.count else { break }
            let e = b[i]
            i += 1
            switch e {
            case UInt8(ascii: "n"): flush(); bytes.append(0x0A)
            case UInt8(ascii: "t"): flush(); bytes.append(0x09)
            case UInt8(ascii: "r"): flush(); bytes.append(0x0D)
            case UInt8(ascii: "b"): flush(); bytes.append(0x08)
            case UInt8(ascii: "f"): flush(); bytes.append(0x0C)
            case UInt8(ascii: "u"):
                let hex = String(decoding: b[i..<min(b.count, i + 4)], as: UTF8.self)
                guard let u = UInt16(hex, radix: 16) else { throw MetadataError.unreadable(detail: "Unexpected ExifTool output") }
                units.append(u)
                i += 4
            default: flush(); bytes.append(e)
            }
        }
        throw MetadataError.unreadable(detail: "Unexpected ExifTool output")
    }
}
