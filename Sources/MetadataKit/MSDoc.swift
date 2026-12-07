import Foundation

/// Reads metadata stored inside legacy binary Office streams (`WordDocument` FIB, `0Table`/`1Table` DOP,
/// saved-by history, comment authors, and PowerPoint `Current User`) that live outside `SummaryInformation`.
enum MSDoc {
    static let group = "MS-DOC"

    static func read(_ file: CompoundFile) -> [Field] {
        var fields: [Field] = []
        if let docIndex = file.streamIndex(named: "WordDocument"),
           let doc = try? file.read(docIndex), doc.count >= 34 {
            fields += readWordStreams(file: file, doc: doc)
        }
        if let userIndex = file.streamIndex(named: "Current User"),
           let raw = try? file.read(userIndex), let user = parseCurrentUser(raw), !user.isEmpty {
            fields.append(ro("CurrentUser", user))
        }
        return fields
    }

    private static func ro(_ name: String, _ value: String, copy: Int = 0, kind: FieldKind? = nil) -> Field {
        Field(id: FieldID(group: group, name: name, copy: copy), value: value, isEditable: false, isDeletable: false, kind: kind)
    }

    private static func readWordStreams(file: CompoundFile, doc: [UInt8]) -> [Field] {
        let ident = doc.u16(0)
        guard [0xA5EC, 0xA5DC, 0x6A62, 0x626A].contains(ident) else { return [] }
        var out: [Field] = []

        let identName: String = switch ident {
        case 0x6A62: "MS Word 97"
        case 0x626A: "Word 98 Mac"
        case 0xA5DC: "Word 6.0/7.0"
        case 0xA5EC: "Word 8.0"
        default: String(format: "0x%04x", ident)
        }
        out.append(ro("Identification", identName))

        if doc.count >= 20 {
            let lang = doc.u16(6)
            if lang != 0 {
                out.append(ro("LanguageCode", languageNames[lang] ?? String(format: "0x%04x", lang)))
            }
            let flags = doc.u16(10)
            let flagText = describeDocFlags(flags)
            if !flagText.isEmpty { out.append(ro("DocFlags", flagText)) }
            let env = doc.u16(18)
            out.append(ro("System", (env & 0x0001) != 0 ? "Macintosh" : "Windows"))
            out.append(ro("Word97", (env & 0x0010) != 0 ? "Yes" : "No"))

            guard ident == 0xA5EC else { return out }
            var pos = 32
            guard pos + 2 <= doc.count else { return out }
            let csw = doc.u16(pos)
            pos += 2 + csw * 2
            guard pos + 2 <= doc.count else { return out }
            let cslw = doc.u16(pos)
            pos += 2 + cslw * 4
            guard pos + 2 <= doc.count else { return out }
            let cbRgFcLcb = doc.u16(pos)
            pos += 2
            let blobBytes = cbRgFcLcb * 8
            guard pos + blobBytes <= doc.count else { return out }

            let tableName = (flags & 0x0200) != 0 ? "1Table" : "0Table"
            if let tableIndex = file.streamIndex(named: tableName),
               let table = try? file.read(tableIndex) {
                if 0xF8 + 8 <= blobBytes {
                    let fcDop = doc.u32(pos + 0xF8), lcbDop = doc.u32(pos + 0xFC)
                    if lcbDop > 0, fcDop + lcbDop <= table.count {
                        out += parseDOP(table.slice(fcDop, lcbDop))
                    }
                }
                if 0x120 + 8 <= blobBytes {
                    let fc = doc.u32(pos + 0x120), lcb = doc.u32(pos + 0x124)
                    if lcb > 0, fc + lcb <= table.count {
                        for (idx, author) in parseCommentBy(table.slice(fc, lcb)).enumerated() {
                            out.append(ro("CommentBy", author, copy: idx))
                        }
                    }
                }
                if 0x238 + 8 <= blobBytes {
                    let fc = doc.u32(pos + 0x238), lcb = doc.u32(pos + 0x23C)
                    if lcb > 0, fc + lcb <= table.count {
                        for (idx, entry) in parseLastSavedBy(table.slice(fc, lcb)).enumerated() {
                            out.append(ro("LastSavedBy", entry, copy: idx))
                        }
                    }
                }
            }
        }
        return out
    }

    private static func parseDOP(_ dop: [UInt8]) -> [Field] {
        var out: [Field] = []
        if dop.count >= 24, let d = dttm(dop.u32(20)) { out.append(ro("CreateDate", d, kind: .date)) }
        if dop.count >= 28, let d = dttm(dop.u32(24)) { out.append(ro("ModifyDate", d, kind: .date)) }
        if dop.count >= 32 {
            let raw = dop.u32(28)
            if let d = dttm(raw) { out.append(ro("LastPrinted", d, kind: .date)) }
        }
        if dop.count >= 34 { out.append(ro("RevisionNumber", String(dop.u16(32)))) }
        if dop.count >= 38 {
            // MS-DOC DopBase.tmEdited is stored in minutes (int32u).
            let minutes = UInt32(bitPattern: Int32(truncatingIfNeeded: dop.u32(34)))
            out.append(ro("TotalEditTime", String(minutes)))
        }
        if dop.count >= 42 { out.append(ro("Words", String(UInt32(bitPattern: Int32(truncatingIfNeeded: dop.u32(38)))))) }
        if dop.count >= 46 { out.append(ro("Characters", String(UInt32(bitPattern: Int32(truncatingIfNeeded: dop.u32(42)))))) }
        if dop.count >= 48 { out.append(ro("Pages", String(dop.u16(46)))) }
        if dop.count >= 52 { out.append(ro("Paragraphs", String(UInt32(bitPattern: Int32(truncatingIfNeeded: dop.u32(48)))))) }
        if dop.count >= 60 { out.append(ro("Lines", String(UInt32(bitPattern: Int32(truncatingIfNeeded: dop.u32(56)))))) }
        return out
    }

    private static func dttm(_ raw: Int) -> String? {
        let val = UInt32(bitPattern: Int32(truncatingIfNeeded: raw))
        guard val != 0 else { return nil }
        let yr = Int((val >> 20) & 0x1FF) + 1900
        let mon = Int((val >> 16) & 0x0F)
        let day = Int((val >> 11) & 0x1F)
        let hr = Int((val >> 6) & 0x1F)
        let min = Int(val & 0x3F)
        guard (1...12).contains(mon), (1...31).contains(day), hr < 24, min < 60 else { return nil }
        return String(format: "%04d-%02d-%02d %02d:%02d:00", yr, mon, day, hr, min)
    }

    private static func parseCommentBy(_ bytes: [UInt8]) -> [String] {
        var pos = 0
        var out: [String] = []
        while pos + 2 <= bytes.count {
            let len = bytes.u16(pos)
            pos += 2
            guard pos + len * 2 <= bytes.count else { break }
            let units = (0..<len).map { UInt16(bytes.u16(pos + 2 * $0)) }
            pos += len * 2
            let s = String(decoding: units.prefix { $0 != 0 }, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { out.append(s) }
        }
        return out
    }

    private static func parseLastSavedBy(_ bytes: [UInt8]) -> [String] {
        guard bytes.count >= 6 else { return [] }
        var num = bytes.u16(2)
        var pos = 6
        var out: [String] = []
        func readUTF16() -> String? {
            guard pos + 2 <= bytes.count else { return nil }
            let len = bytes.u16(pos)
            pos += 2
            guard pos + len * 2 <= bytes.count else { return nil }
            let units = (0..<len).map { UInt16(bytes.u16(pos + 2 * $0)) }
            pos += len * 2
            return String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
        }
        while num >= 2 {
            guard let author = readUTF16(), let path = readUTF16() else { break }
            if !author.isEmpty || !path.isEmpty {
                out.append(path.isEmpty ? author : "\(author) (\(path))")
            }
            num -= 2
        }
        return out
    }

    private static func parseCurrentUser(_ bytes: [UInt8]) -> String? {
        // PowerPoint CurrentUserAtom: record header (8 bytes) + size(4) + headerToken(4) + offsetToCurrentEdit(4) + lenUserName(2) + docFileVersion(2) + major(1) + minor(1) + unused(2) + ansiUserName...
        guard bytes.count >= 28 else { return nil }
        let len = bytes.u16(20)
        guard len > 0, 28 + len <= bytes.count else { return nil }
        let ansi = bytes.slice(28, len)
        let unicodeOffset = 28 + len
        if unicodeOffset + len * 2 <= bytes.count {
            let units = (0..<len).map { UInt16(bytes.u16(unicodeOffset + 2 * $0)) }
            let wide = String(decoding: units.prefix { $0 != 0 }, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !wide.isEmpty { return wide }
        }
        return String(bytes: ansi.prefix { $0 != 0 }, encoding: .isoLatin1)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func describeDocFlags(_ raw: Int) -> String {
        let labels: [(Int, String)] = [
            (0, "Template"), (1, "AutoText only"), (2, "Complex"), (3, "Has picture"),
            (8, "Encrypted"), (9, "1Table"), (10, "Read only"), (11, "Passworded"),
            (12, "ExtChar"), (13, "Load override"), (14, "Far east"), (15, "Obfuscated"),
        ]
        return labels.compactMap { (raw & (1 << $0.0)) != 0 ? $0.1 : nil }.joined(separator: ", ")
    }

    private static let languageNames: [Int: String] = [
        0x0400: "None", 0x0401: "Arabic", 0x0404: "Traditional Chinese", 0x0804: "Simplified Chinese",
        0x0407: "German", 0x0807: "German (Swiss)", 0x0409: "English (US)", 0x0809: "English (UK)",
        0x0C09: "English (Australia)", 0x040A: "Spanish", 0x080A: "Spanish (Mexico)", 0x040C: "French",
        0x0C0C: "French (Canada)", 0x0410: "Italian", 0x0411: "Japanese", 0x0412: "Korean",
        0x0413: "Dutch", 0x0416: "Portuguese (Brazil)", 0x0816: "Portuguese", 0x0419: "Russian",
    ]
}
