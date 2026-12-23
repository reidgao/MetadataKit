import Foundation
import PDFKit

/// Removes what a file records about its earlier versions. Unlike metadata edits this rewrites more of the
/// file, so it runs only when asked to, and the result is checked before it replaces anything.
public enum HistoryCleaner {
    /// Whether this kind of file can have its history removed.
    public static func supports(_ url: URL) -> Bool {
        ["pdf", "docx", "docm", "dotx", "dotm"].contains(url.pathExtension.lowercased())
    }

    /// Whether the file records earlier versions, tracked changes or comments, and they can be removed. The answer
    /// is the one a full comparison gives, in the time a folder with thousands of files allows.
    public static func hasRemovableHistory(_ url: URL) -> Bool {
        guard supports(url), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        if url.pathExtension.lowercased() == "pdf" {
            return PDFHistory.hasEarlierRevisions(data) && obstacle([UInt8](data)) == nil
        }
        guard let zip = try? ZipArchive(bytes: [UInt8](data)), let word = try? WordCleaner.inspect(zip) else { return false }
        return word.recordedCount > 0
    }

    /// Why this file's history can't be removed (it is signed or encrypted), or nil when it can.
    public static func obstacle(_ url: URL) -> MetadataError? {
        guard url.pathExtension.lowercased() == "pdf", let bytes = try? [UInt8](Data(contentsOf: url)) else { return nil }
        return obstacle(bytes)
    }

    private static func obstacle(_ bytes: [UInt8]) -> MetadataError? {
        guard let pdf = try? PDFFile(bytes: bytes) else { return nil }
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

        var roots: [Int] = []
        for name in ["Root", "Info"] {
            if let value = pdf.trailer[name] { collect(value, into: &roots) }
        }
        let kept = try reachable(from: roots, in: pdf)
        let header = Array(bytes[pdf.base..<min(pdf.base + 8, bytes.count)])  // "%PDF-1.x"
        var out = header + Array("\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)
        var offsets: [Int: (offset: Int, gen: Int)] = [:]
        for num in kept.sorted() {
            try Task.checkCancellation()
            switch pdf.xref[num] {
            case .offset(let off, let gen)?:
                guard let object = try pdf.object(num) else { continue }
                offsets[num] = (out.count, gen)
                out += bytes[(pdf.base + off)..<object.body.upperBound] + Array("endobj\n".utf8)
            case .compressed(let stream, _)?:
                guard let entry = try pdf.objectStreamEntry(num, in: stream) else { throw MetadataError.historyWouldChangeContent }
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
    static func reachable(from roots: [Int], in pdf: PDFFile) throws -> Set<Int> {
        var seen = Set<Int>()
        var queue = roots
        while let num = queue.popLast() {
            try Task.checkCancellation()
            guard seen.insert(num).inserted, let value = try pdf.value(num) else { continue }
            collect(value, into: &queue)
        }
        return seen
    }

    static func collect(_ value: PDFValue, into queue: inout [Int]) {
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
              before.pageCount > 0, before.pageCount == after.pageCount else { throw MetadataError.historyWouldChangeContent }
        for index in 0..<before.pageCount {
            try Task.checkCancellation()
            guard let old = before.page(at: index), let new = after.page(at: index),
                  old.bounds(for: .mediaBox) == new.bounds(for: .mediaBox), old.rotation == new.rotation,
                  old.string == new.string,
                  old.annotations.map(\.widgetStringValue) == new.annotations.map(\.widgetStringValue) else {
                throw MetadataError.historyWouldChangeContent
            }
        }
    }
}

/// Inspect and accept revisions by namespace, independently of the human-readable change preview.
/// Only the removed elements disappear. In particular, a comment reference may share its run
/// with text, tabs, line breaks, drawings or footnote references.
enum WordCleaner {
    private static let namespaces: Set<String> = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
        "http://purl.oclc.org/ooxml/wordprocessingml/main",
    ]
    private static let removed: Set<String> = [
        "del", "moveFrom", "rPrChange", "pPrChange", "sectPrChange", "tblPrChange", "tblPrExChange",
        "trPrChange", "tcPrChange", "tblGridChange", "numberingChange", "moveFromRangeStart",
        "moveFromRangeEnd", "moveToRangeStart", "moveToRangeEnd", "commentRangeStart", "commentRangeEnd",
        "commentReference", "customXmlInsRangeStart", "customXmlInsRangeEnd", "customXmlDelRangeStart",
        "customXmlDelRangeEnd", "customXmlMoveFromRangeStart", "customXmlMoveFromRangeEnd",
        "customXmlMoveToRangeStart", "customXmlMoveToRangeEnd", "cellIns", "cellDel", "cellMerge",
    ]
    private static let unwrapped: Set<String> = ["ins", "moveTo"]
    private static let commentTypes: Set<String> = ["comments", "commentsExtended", "commentsIds", "commentsExtensible", "people"]
    private static let options: XMLNode.Options = [.nodePreserveAll, .nodeLoadExternalEntitiesNever]

    struct Inspection {
        var recordedCount = 0
        var main = "word/document.xml"
        var comments = "word/comments.xml"
        var changes: [String: [UInt8]] = [:]
        var deleted = Set<String>()
    }

    static func clean(_ bytes: [UInt8]) throws -> [UInt8] {
        let zip = try ZipArchive(bytes: bytes)
        let result = try inspect(zip, rewriting: true)
        guard !result.changes.isEmpty || !result.deleted.isEmpty else { return bytes }
        return try zip.patched(result.changes, removing: result.deleted)
    }

    private static func parse(_ bytes: [UInt8]) throws -> XMLDocument {
        let document = try XMLDocument(data: Data(bytes), options: options)
        guard document.dtd == nil, document.rootElement() != nil else {
            throw MetadataError.malformed(detail: "Invalid Word XML")
        }
        return document
    }

    static func inspect(_ zip: ZipArchive, rewriting: Bool = false) throws -> Inspection {
        var result = Inspection()
        var parts = Set(zip.entries.map(\.name).filter { $0.hasPrefix("word/") && $0.hasSuffix(".xml") })
        var references = [(String, XMLDocument, [(XMLElement, String)])]()
        for name in commentTypes where zip.entry(named: "word/\(name).xml") != nil {
            result.deleted.insert("word/\(name).xml")
        }
        for entry in zip.entries where entry.name.hasSuffix(".rels") {
            try Task.checkCancellation()
            guard let data = try zip.read(entry.name) else { continue }
            let doc = try parse(data)
            let base = (entry.name as NSString).deletingLastPathComponent as NSString
            let directory = base.deletingLastPathComponent
            var links: [(XMLElement, String)] = []
            for case let item as XMLElement in doc.rootElement()?.children ?? [] where item.localName == "Relationship" {
                guard item.attribute(forName: "TargetMode")?.stringValue != "External",
                      let target = item.attribute(forName: "Target")?.stringValue?.removingPercentEncoding,
                      let kind = item.attribute(forName: "Type")?.stringValue?.split(separator: "/").last else { continue }
                let path = (target.hasPrefix("/") ? target : "/\(directory)/\(target)") as NSString
                let part = String(path.standardizingPath.drop(while: { $0 == "/" }))
                if kind == "officeDocument" && entry.name == "_rels/.rels" { result.main = part }
                if commentTypes.contains(String(kind)) {
                    if kind == "comments" { result.comments = part }
                    result.deleted.insert(part)
                } else if ["header", "footer", "footnotes", "endnotes", "glossaryDocument", "styles", "numbering"].contains(kind) {
                    guard zip.entry(named: part) != nil else { throw MetadataError.malformed(detail: "Missing Word part") }
                    parts.insert(part)
                }
                if rewriting { links.append((item, part)) }
            }
            if rewriting { references.append((entry.name, doc, links)) }
        }
        parts.insert(result.main)
        guard zip.entry(named: result.main) != nil, !result.deleted.contains(result.main) else {
            throw MetadataError.malformed(detail: "Missing Word document")
        }
        for name in result.deleted {
            let path = name as NSString
            let rels = path.deletingLastPathComponent + "/_rels/" + path.lastPathComponent + ".rels"
            if zip.entry(named: rels) != nil { result.deleted.insert(rels) }
        }
        var comments = 0
        var anchors = 0
        for name in parts.union(result.deleted).sorted() where !name.hasSuffix(".rels") {
            try Task.checkCancellation()
            guard let data = try zip.read(name) else { throw MetadataError.malformed(detail: "Missing Word part") }
            let document = try parse(data)
            guard let root = document.rootElement() else { throw MetadataError.malformed(detail: "Missing XML root") }
            if name == result.main, wordName(root) != "document" { throw MetadataError.malformed(detail: "Invalid Word document") }
            if result.deleted.contains(name) {
                guard ["comments", "commentsEx", "commentsIds", "commentsExtensible", "people"].contains(root.localName ?? "") else {
                    throw MetadataError.unsupportedStructure(detail: "Unrecognised comment part")
                }
                comments += (root.children ?? []).filter { $0.localName == "comment" }.count
                continue
            }
            var count = 0
            var references = Set<String>()
            try visit(root) { element in
                guard let tag = wordName(element), removed.contains(tag) || unwrapped.contains(tag) else { return }
                if tag.hasPrefix("comment") {
                    let id = element.attributes?.first { $0.localName == "id" }?.stringValue ?? ""
                    references.insert(id)
                } else { count += 1 }
            }
            result.recordedCount += count
            anchors += references.count
            if rewriting && (count > 0 || !references.isEmpty) {
                let expected = try content(root, accepting: true)
                try clean(root)
                let encoded = [UInt8](document.xmlData(options: [.nodePreserveAll]))
                guard let saved = try parse(encoded).rootElement(), try content(saved, accepting: false) == expected else {
                    throw MetadataError.historyWouldChangeContent
                }
                result.changes[name] = encoded
            }
        }
        result.recordedCount += max(anchors, comments, result.deleted.isEmpty ? 0 : 1)
        if rewriting && !result.deleted.isEmpty {
            for (name, doc, links) in references where !result.deleted.contains(name) {
                let dead = links.filter { result.deleted.contains($0.1) }
                if dead.isEmpty { continue }
                for (item, _) in dead { item.detach() }
                result.changes[name] = [UInt8](doc.xmlData(options: [.nodePreserveAll]))
            }
            if let data = try zip.read("[Content_Types].xml") {
                let doc = try parse(data)
                for case let node as XMLElement in doc.rootElement()?.children ?? [] where node.localName == "Override" {
                    if let path = node.attribute(forName: "PartName")?.stringValue?.removingPercentEncoding,
                       result.deleted.contains(String(path.dropFirst())) { node.detach() }
                }
                result.changes["[Content_Types].xml"] = [UInt8](doc.xmlData(options: [.nodePreserveAll]))
            }
        }
        return result
    }

    private static func wordName(_ element: XMLElement) -> String? {
        guard let uri = element.uri, namespaces.contains(uri) else { return nil }
        return element.localName
    }

    private static func visit(_ element: XMLElement, depth: Int = 0, _ body: (XMLElement) throws -> Void) throws {
        guard depth < 256 else { throw MetadataError.tooLarge(detail: "Word XML nesting") }
        try body(element)
        for case let child as XMLElement in element.children ?? [] { try visit(child, depth: depth + 1, body) }
    }

    /// Compare the accepted content with a fresh parse of the actual serialized output.
    private static func content(_ root: XMLElement, accepting: Bool) throws -> [String] {
        var tokens: [String] = []
        func walk(_ node: XMLElement, depth: Int) throws {
            guard depth < 256 else { throw MetadataError.tooLarge(detail: "Word XML nesting") }
            let tag = wordName(node) ?? ""
            if accepting && removed.contains(tag) { return }
            let preserve = !accepting || !unwrapped.contains(tag)
            if preserve {
                tokens.append(node.name ?? "")
                for attr in node.attributes ?? [] { tokens.append(attr.name ?? ""); tokens.append(attr.stringValue ?? "") }
            }
            for child in node.children ?? [] {
                if let element = child as? XMLElement { try walk(element, depth: depth + 1) }
                else if child.kind == .text, let value = child.stringValue,
                        ["t", "instrText"].contains(tag) || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    tokens.append(value)
                }
            }
            if preserve { tokens.append("/") }
        }
        try walk(root, depth: 0)
        return tokens
    }

    private static func clean(_ element: XMLElement) throws {
        var index = 0
        while index < element.childCount {
            guard let child = element.child(at: index) as? XMLElement else { index += 1; continue }
            let tag = wordName(child) ?? ""
            if removed.contains(tag) {
                // Row, cell and paragraph-mark deletion require structural merges.
                if tag == "cellDel" || tag == "cellMerge" || (tag == "del" && ["trPr", "rPr"].contains(wordName(element) ?? "")) {
                    throw MetadataError.unsupportedStructure(detail: "Structural Word revision")
                }
                element.removeChild(at: index)
            } else if unwrapped.contains(tag) {
                try clean(child)
                let content = child.children ?? []
                for node in content { node.detach() }
                element.removeChild(at: index)
                if !content.isEmpty { element.insertChildren(content, at: index) }
                index += content.count
            } else {
                try clean(child)
                index += 1
            }
        }
    }
}
