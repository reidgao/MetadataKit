import Foundation
import PDFKit

/// Removes what a file records about its earlier versions. Unlike metadata edits this rewrites more of the
/// file, so it runs only when asked to, and the result is checked before it replaces anything.
public enum HistoryCleaner {
    /// Whether this kind of file can have its history removed.
    public static func supports(_ url: URL) -> Bool {
        ["pdf", "docx", "docm", "dotx", "dotm"].contains(url.pathExtension.lowercased())
    }

    /// Why this file's history can't be removed (it is signed or encrypted), or nil when it can.
    public static func obstacle(_ url: URL) -> MetadataError? {
        guard url.pathExtension.lowercased() == "pdf", let bytes = try? [UInt8](Data(contentsOf: url)),
              let pdf = try? PDFFile(bytes: bytes) else { return nil }
        if pdf.isEncrypted { return .encryptedPDF }
        if pdf.isSigned { return .signedPDF }
        return nil
    }

    /// The file's bytes without its history; nil when there is nothing to remove.
    static func clean(_ bytes: [UInt8], pathExtension: String) throws -> [UInt8]? {
        let cleaned = pathExtension.lowercased() == "pdf" ? try PDFCompactor.compact(bytes) : try WordCleaner.clean(bytes)
        return cleaned == bytes ? nil : cleaned
    }
}

/// Rewrites a PDF as a single revision that holds only the objects its current version uses, each copied
/// byte for byte (objects from object streams are written out on their own, unchanged). Earlier revisions,
/// objects nothing points to any more, and the cross-reference streams that indexed them are left behind.
enum PDFCompactor {
    static func compact(_ bytes: [UInt8]) throws -> [UInt8] {
        let pdf = try PDFFile(bytes: bytes)
        guard !pdf.isEncrypted else { throw MetadataError.encryptedPDF }
        guard !pdf.isSigned else { throw MetadataError.signedPDF }

        let roots = ["Root", "Info"].compactMap { pdf.trailer[$0]?.ref?.num }
        let kept = try reachable(from: roots, in: pdf)
        let header = Array(bytes[pdf.base..<min(pdf.base + 8, bytes.count)])  // "%PDF-1.x"
        var out = header + Array("\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)
        var offsets: [Int: (offset: Int, gen: Int)] = [:]
        for num in kept.sorted() {
            switch pdf.xref[num] {
            case .offset(let off, let gen)?:
                guard let object = try pdf.object(num) else { continue }
                offsets[num] = (out.count, gen)
                out += bytes[(pdf.base + off)..<object.body.upperBound] + Array("endobj\n".utf8)
            case .compressed(let stream, _)?:
                guard let entry = try pdf.objectStreamEntry(num, in: stream) else { continue }
                offsets[num] = (out.count, 0)
                out += Array("\(num) 0 obj\n".utf8) + Array(entry.data[entry.range]) + Array("\nendobj\n".utf8)
            default:
                continue
            }
        }
        let size = (offsets.keys.max() ?? 0) + 1
        let xref = out.count
        out += Array("xref\n0 \(size)\n0000000000 65535 f \n".utf8)
        for num in 1..<size {
            if let (offset, gen) = offsets[num] {
                out += Array(String(format: "%010d %05d n \n", offset, gen).utf8)
            } else {
                out += Array("0000000000 65535 f \n".utf8)
            }
        }
        var trailer = Array("trailer\n<</Size \(size)".utf8)
        for entry in pdf.trailer.entries where ["Root", "Info", "ID"].contains(entry.key) {
            if entry.key == "Info", let num = entry.value.ref?.num, offsets[num] == nil { continue }
            trailer += entry.rawKey + Array(" ".utf8) + entry.rawValue
        }
        out += trailer + Array(">>\nstartxref\n\(xref)\n%%EOF\n".utf8)
        try confirmSameDocument(bytes, out)
        return out
    }

    /// Every object the given ones point to, directly or through others.
    private static func reachable(from roots: [Int], in pdf: PDFFile) throws -> Set<Int> {
        var seen = Set<Int>()
        var queue = roots
        while let num = queue.popLast() {
            guard seen.insert(num).inserted, let value = try pdf.value(num) else { continue }
            collect(value, into: &queue)
        }
        return seen
    }

    private static func collect(_ value: PDFValue, into queue: inout [Int]) {
        switch value {
        case .ref(let num, _): queue.append(num)
        case .array(let items): items.forEach { collect($0, into: &queue) }
        case .dict(let dict): dict.entries.forEach { collect($0.value, into: &queue) }
        default: break
        }
    }

    /// The rewritten file must show the same pages with the same text and form values, or nothing is written.
    private static func confirmSameDocument(_ original: [UInt8], _ rewritten: [UInt8]) throws {
        guard let before = PDFDocument(data: Data(original)), let after = PDFDocument(data: Data(rewritten)),
              before.pageCount == after.pageCount else { throw MetadataError.historyWouldChangeContent }
        for index in 0..<before.pageCount {
            let old = before.page(at: index), new = after.page(at: index)
            guard old?.string == new?.string,
                  old?.annotations.map(\.widgetStringValue) == new?.annotations.map(\.widgetStringValue) else {
                throw MetadataError.historyWouldChangeContent
            }
        }
    }
}

/// Accepts every tracked change in a Word document (insertions stay, deletions go, formatting changes keep
/// their new formatting) and removes every comment. Only the parts that hold them are rewritten; every other
/// part of the file stays byte for byte.
enum WordCleaner {
    /// Elements that record an earlier state or who changed what; removed with everything in them.
    private static let removed: Set<String> = [
        "w:del", "w:moveFrom", "w:rPrChange", "w:pPrChange", "w:sectPrChange", "w:tblPrChange", "w:tblPrExChange",
        "w:trPrChange", "w:tcPrChange", "w:tblGridChange", "w:numberingChange", "w:moveFromRangeStart",
        "w:moveFromRangeEnd", "w:moveToRangeStart", "w:moveToRangeEnd", "w:commentRangeStart", "w:commentRangeEnd",
        "w:customXmlInsRangeStart", "w:customXmlInsRangeEnd", "w:customXmlDelRangeStart", "w:customXmlDelRangeEnd",
    ]
    /// Elements whose content is the current text; they are replaced by their content.
    private static let unwrapped: Set<String> = ["w:ins", "w:moveTo"]
    /// Parts that only exist for comments and the people who made them.
    private static let commentParts = ["word/comments.xml", "word/commentsExtended.xml", "word/commentsIds.xml",
                                       "word/commentsExtensible.xml", "word/people.xml"]

    static func clean(_ bytes: [UInt8]) throws -> [UInt8] {
        let zip = try ZipArchive(bytes: bytes)
        var replacements: [String: [UInt8]] = [:]
        for entry in zip.entries where entry.name.hasPrefix("word/") && entry.name.hasSuffix(".xml")
            && !commentParts.contains(entry.name) {
            guard let data = try zip.read(entry.name), let text = String(bytes: data, encoding: .utf8),
                  ["w:ins ", "w:ins>", "w:del ", "w:del>", "w:moveFrom", "w:moveTo", "Change", "w:comment"].contains(where: text.contains)
            else { continue }
            let cleaned = try cleanPart(Data(data))
            if cleaned != data { replacements[entry.name] = cleaned }
        }
        let gone = Set(commentParts.filter { zip.entry(named: $0) != nil })
        if !gone.isEmpty {
            if let rels = try zip.read("word/_rels/document.xml.rels") {
                replacements["word/_rels/document.xml.rels"] = try withoutRelationships(to: gone, in: Data(rels))
            }
            if let types = try zip.read("[Content_Types].xml") {
                replacements["[Content_Types].xml"] = try withoutOverrides(for: gone, in: Data(types))
            }
        }
        guard !replacements.isEmpty || !gone.isEmpty else { return bytes }
        return try zip.patched(replacements, removing: gone)
    }

    private static func cleanPart(_ data: Data) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        if let root = document.rootElement() { clean(root) }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }

    private static func clean(_ element: XMLElement) {
        var index = 0
        while index < element.childCount {
            guard let child = element.child(at: index) as? XMLElement, let name = child.name else {
                index += 1
                continue
            }
            if removed.contains(name) || (name == "w:r" && containsCommentReference(child)) {
                element.removeChild(at: index)
            } else if unwrapped.contains(name) {
                clean(child)
                let content = (child.children ?? []).compactMap { $0.copy() as? XMLNode }
                element.removeChild(at: index)
                // An empty marker (a paragraph mark that was inserted) has no content to keep.
                element.insertChildren(content, at: index)
                index += content.count
            } else {
                clean(child)
                index += 1
            }
        }
    }

    private static func containsCommentReference(_ run: XMLElement) -> Bool {
        (run.children ?? []).contains { ($0 as? XMLElement)?.name == "w:commentReference" }
    }

    private static func withoutRelationships(to parts: Set<String>, in data: Data) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        for element in document.rootElement()?.elements(forName: "Relationship") ?? [] {
            if let target = element.attribute(forName: "Target")?.stringValue, parts.contains("word/" + target) {
                element.detach()
            }
        }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }

    private static func withoutOverrides(for parts: Set<String>, in data: Data) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        for element in document.rootElement()?.elements(forName: "Override") ?? [] {
            if let name = element.attribute(forName: "PartName")?.stringValue, parts.contains(String(name.dropFirst())) {
                element.detach()
            }
        }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }
}
