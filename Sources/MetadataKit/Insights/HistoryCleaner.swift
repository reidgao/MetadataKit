import Foundation
import PDFKit

/// Removes what a file records about its earlier versions and what people wrote beside its contents. Unlike metadata
/// edits this rewrites more of the file, so it runs only when asked to, and the result is checked before it replaces
/// anything.
public enum HistoryCleaner {
    /// Whether this kind of file can have its history removed.
    public static func supports(_ url: URL) -> Bool {
        ["pdf", "docx", "docm", "dotx", "dotm"].contains(url.pathExtension.lowercased()) || OfficeReview.supports(url)
    }

    /// Workbooks and presentations: what they record is comments, notes and who edited them, not earlier versions or
    /// tracked changes.
    public static func removesOnlyNotes(_ url: URL) -> Bool { OfficeReview.supports(url) }

    /// Whether finding no comments, notes or hidden content in the file means that it has none. Other documents,
    /// workbooks and presentations can hold them too, but nothing here reads them. The same goes for comments in the
    /// current version of a PDF, for files embedded in a workbook or presentation, and for drawings that can't be read.
    public static func canCheck(_ url: URL) -> Bool {
        if OfficeReview.supports(url) { return (try? OfficeReview(contentsOf: url).hasDoubtfulParts()) == false }
        if url.pathExtension.lowercased() == "pdf" { return PDFHistory.hasComments(url) == false }
        return supports(url) || !(textDocuments.contains(url.pathExtension.lowercased()) || isContainer(url))
    }

    /// The document formats that are plain text inside, so that only the name tells.
    private static let textDocuments: Set<String> = ["rtf", "wpd", "fodt", "fods", "fodp"]

    /// All the others are a ZIP archive, the compound file of older Office versions, or a folder, whatever they are
    /// called.
    private static func isContainer(_ url: URL) -> Bool {
        guard let start = try? FileHandle(forReadingFrom: url).read(upToCount: 4) ?? Data() else { return true }
        return start.starts(with: "PK".utf8) || start == Data([0xD0, 0xCF, 0x11, 0xE0])
    }

    /// Whether the file records earlier versions, tracked changes, comments, speaker notes or who edited it, and all of
    /// that can be removed. The answer is the one a full comparison gives, in the time a folder with thousands of files
    /// allows.
    public static func hasRemovableHistory(_ url: URL) -> Bool {
        guard supports(url), let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        if url.pathExtension.lowercased() == "pdf" {
            return PDFHistory.hasEarlierRevisions(data) && obstacle([UInt8](data)) == nil
        }
        if OfficeReview.supports(url) {
            guard let review = try? OfficeReview(bytes: [UInt8](data)) else { return false }
            return !review.changes.isEmpty && !review.package.isSigned
        }
        guard let zip = try? ZipArchive(bytes: [UInt8](data)), let word = try? WordCleaner.inspect(zip) else { return false }
        return word.recordedCount > 0
    }

    /// Why this file's history can't be removed (it is signed or encrypted), or nil when it can.
    public static func obstacle(_ url: URL) -> MetadataError? {
        let isOffice = OfficeReview.supports(url)
        guard isOffice || url.pathExtension.lowercased() == "pdf", let bytes = try? [UInt8](Data(contentsOf: url)) else { return nil }
        if isOffice { return (try? OfficePackage(ZipArchive(bytes: bytes)))?.isSigned == true ? .signedOffice : nil }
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
        let cleaned = pathExtension.lowercased() == "pdf" ? try PDFCompactor.compact(bytes)
            : OfficeReview.supports(pathExtension: pathExtension) ? try OfficeCleaner.clean(bytes) : try WordCleaner.clean(bytes)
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
/// Only the removed elements disappear, and the rest of each part stays byte for byte. In particular, a comment
/// reference may share its run with text, tabs, line breaks, drawings or footnote references.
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
    /// The parts for comments, the people in them and the tasks they assign: how the type of a link to each ends, and
    /// where Word keeps it, because the link can be missing.
    private static let commentParts = [
        "comments": "word/comments.xml", "commentsExtended": "word/commentsExtended.xml",
        "commentsIds": "word/commentsIds.xml", "commentsExtensible": "word/commentsExtensible.xml",
        "people": "word/people.xml", "documenttasks": "word/documenttasks/documenttasks1.xml",
    ]
    /// The other parts that can have tracked changes and comments, by how the type of a link to each ends.
    private static let textParts: Set<String> = ["header", "footer", "footnotes", "endnotes", "glossaryDocument", "styles", "numbering"]
    /// The parts that belong to the document as a whole. It needs most of them without ever naming the link, so they
    /// stay whatever happens to a piece of text.
    private static let documentParts = textParts.union(["stylesWithEffects", "settings", "webSettings", "fontTable", "theme", "vbaProject"])

    struct Inspection {
        var recordedCount = 0
        var main = "word/document.xml"
        var comments = "word/comments.xml"
        var changes: [String: [UInt8]] = [:]
        /// The parts for comments.
        var deleted = Set<String>()
        /// The links in the file, by the entry they are in.
        fileprivate var links: [String: XMLPart] = [:]
    }

    private struct Link {
        let id: String
        /// How its type ends, such as "image".
        let kind: String
        /// Nil when it leads out of the file.
        let part: String?
    }

    static func clean(_ bytes: [UInt8]) throws -> [UInt8] {
        let zip = try ZipArchive(bytes: bytes)
        let result = try inspect(zip, rewriting: true)
        return try rewrite(zip, result, with: result.changes)
    }

    static func inspect(_ zip: ZipArchive, rewriting: Bool = false) throws -> Inspection {
        var result = Inspection()
        var parts = Set(zip.entries.map(\.name).filter { $0.hasPrefix("word/") && $0.hasSuffix(".xml") })
        result.deleted = Set(commentParts.values.filter { zip.entry(named: $0) != nil })
        for entry in zip.entries where entry.name.lowercased().hasSuffix(".rels") {
            try Task.checkCancellation()
            guard let data = try zip.read(entry.name) else { continue }
            let relationships = try XMLPart(data)
            for item in relationships.elements {
                guard let link = link(item, in: entry.name), let part = link.part else { continue }
                if link.kind == "officeDocument" && entry.name == "_rels/.rels" { result.main = part }
                if commentParts[link.kind] != nil {
                    if link.kind == "comments" { result.comments = part }
                    result.deleted.insert(part)
                } else if textParts.contains(link.kind) {
                    guard zip.entry(named: part) != nil else { throw MetadataError.malformed(detail: "Missing Word part") }
                    parts.insert(part)
                }
            }
            result.links[entry.name] = relationships
        }
        parts.insert(result.main)
        guard zip.entry(named: result.main) != nil, !result.deleted.contains(result.main) else {
            throw MetadataError.malformed(detail: "Missing Word document")
        }
        var comments = 0
        var anchors = 0
        // Another program can take a comment part out and leave the link to it, which goes too.
        let entries = Set(zip.entries.map { key($0.name) })
        for name in parts.union(result.deleted.filter { entries.contains($0.lowercased()) }).sorted() {
            try Task.checkCancellation()
            guard let data = try zip.read(name) else { throw MetadataError.malformed(detail: "Missing Word part") }
            let part = try XMLPart(data)
            if name == result.main, part.elements.first.flatMap(wordName) != "document" {
                throw MetadataError.malformed(detail: "Invalid Word document")
            }
            if result.deleted.contains(name) {
                guard ["comments", "commentsEx", "commentsIds", "commentsExtensible", "people", "Tasks"].contains(part.elements.first?.name) else {
                    throw MetadataError.unsupportedStructure(detail: "Unrecognised comment part")
                }
                comments += part.elements.filter { $0.parent == 0 && $0.name == "comment" }.count
                continue
            }
            var anchored = Set<String>()
            for element in part.elements {
                guard let tag = wordName(element), removed.contains(tag) || unwrapped.contains(tag) else { continue }
                if tag.hasPrefix("comment") {
                    anchored.insert(element.attributes.first { $0.key == "id" || $0.key.hasSuffix(":id") }?.value ?? "")
                } else {
                    result.recordedCount += 1
                }
            }
            anchors += anchored.count
            if rewriting { result.changes[name] = try part.cutting { try cut($0, in: part) } }
        }
        result.recordedCount += max(anchors, comments, result.deleted.isEmpty ? 0 : 1)
        return result
    }

    /// The file with `changes` made to its parts, and without its comments. The links that only what the changes took
    /// out used go as well, and so do the files that nothing leads to any more, such as a picture in deleted text.
    static func rewrite(_ zip: ZipArchive, _ file: Inspection, with changes: [String: [UInt8]]) throws -> [UInt8] {
        guard !changes.isEmpty || !file.deleted.isEmpty else { return zip.bytes }
        let unused = try unusedLinks(in: zip, file, after: changes)
        let gone = abandoned(in: file, without: unused)
        var changes = changes
        for (name, relationships) in file.links where !gone.contains(key(name)) {
            changes[name] = try relationships.cutting { item in
                guard let link = link(item, in: name) else { return nil }
                return unused[name]?.contains(link.id) == true || link.part.map { gone.contains($0.lowercased()) } == true ? .element : nil
            }
        }
        if !gone.isEmpty, let data = try zip.read("[Content_Types].xml") {
            changes["[Content_Types].xml"] = try XMLPart(data).cutting { item in
                guard item.parent == 0, item.name == "Override", let name = item.attributes["PartName"] else { return nil }
                return gone.contains(key(name)) ? .element : nil
            }
        }
        return try zip.patched(changes, removing: Set(zip.entries.map(\.name).filter { gone.contains(key($0)) }))
    }

    /// The links that parts used before `changes` and don't after, by the entry they are in and their ID.
    private static func unusedLinks(in zip: ZipArchive, _ file: Inspection, after changes: [String: [UInt8]]) throws -> [String: Set<String>] {
        let entries = Dictionary(zip.entries.map { (key($0.name), $0.name) }) { first, _ in first }
        var unused: [String: Set<String>] = [:]
        for (name, relationships) in file.links {
            try Task.checkCancellation()
            guard let part = entries[owner(of: name)], let after = changes[part], let before = try zip.read(part) else { continue }
            let links = relationships.elements.compactMap { link($0, in: name) }.filter { !documentParts.contains($0.kind) }
            func used(in part: [UInt8]) throws -> Set<String> {
                let named = try Set(OfficeElement.parse(part).all.flatMap(\.references))
                // The drawing of a diagram repeats all its text. The document links to it, but only the diagram's data names that link.
                let diagrams = links.filter { $0.kind == "diagramData" && named.contains($0.id) }.compactMap(\.part)
                let data = try diagrams.compactMap { try entries[$0.lowercased()].flatMap { try zip.read($0) } }.map(OfficeElement.parse)
                return named.union(data.flatMap(\.all).compactMap { $0.attributes["relId"] })
            }
            unused[name] = try used(in: before).subtracting(used(in: after)).intersection(links.map(\.id))
        }
        return unused
    }

    /// The comment parts and the files that only they and the `unused` links lead to, by `key`.
    private static func abandoned(in file: Inspection, without unused: [String: Set<String>]) -> Set<String> {
        let comments = Set(file.deleted.map { $0.lowercased() })
        var lost = comments
        var links: [String: [String]] = [:]
        for (name, relationships) in file.links {
            let all = relationships.elements.compactMap { link($0, in: name) }
            let left = all.filter { unused[name]?.contains($0.id) != true }
            links[owner(of: name), default: []] += [key(name)] + left.compactMap { $0.part?.lowercased() }
            lost.formUnion(all.filter { unused[name]?.contains($0.id) == true }.compactMap { $0.part?.lowercased() })
        }
        let used = reachable(from: lost, by: links)
        let others = links.filter { !comments.contains($0.key) }
        // Parts that these don't lead to keep their files. So do the ones no Word file can do without, because a
        // comment's links can name anything.
        let needed = ["", "[content_types].xml", file.main.lowercased()]
        let kept = reachable(from: needed + others.keys.filter { !used.contains($0) }, by: others)
        return comments.union(used.subtracting(kept))
    }

    /// The part whose links an entry holds: `word/_rels/comments.xml.rels` belongs to `word/comments.xml`, and
    /// `_rels/.rels` to the file as a whole.
    private static func owner(of relationships: String) -> String {
        let path = key(relationships) as NSString
        let folder = (path.deletingLastPathComponent as NSString).deletingLastPathComponent as NSString
        return folder.appendingPathComponent(String(path.lastPathComponent.dropLast(".rels".count)))
    }

    /// The given parts and all that they lead to, directly or through others.
    private static func reachable(from parts: some Sequence<String>, by links: [String: [String]]) -> Set<String> {
        var seen = Set<String>()
        var queue = Array(parts)
        while let part = queue.popLast() {
            if seen.insert(part).inserted { queue += links[part] ?? [] }
        }
        return seen
    }

    /// Part names are the same in upper and lower case, and can have escapes and a slash in front.
    private static func key(_ name: String) -> String {
        String((name.removingPercentEncoding ?? name).lowercased().drop { $0 == "/" })
    }

    /// What an element of an entry with links says, or nil when it isn't one.
    private static func link(_ item: XMLPart.Element, in relationships: String) -> Link? {
        guard item.parent == 0, item.name == "Relationship" else { return nil }
        let target = item.attributes["TargetMode"] == "External" ? nil : item.attributes["Target"].map { $0.removingPercentEncoding ?? $0 }
        let base = (relationships as NSString).deletingLastPathComponent as NSString
        let path = target.map { ($0.hasPrefix("/") ? $0 : "/\(base.deletingLastPathComponent)/\($0)") as NSString }
        return Link(id: item.attributes["Id"] ?? "", kind: String(item.attributes["Type"]?.split(separator: "/").last ?? ""),
                    part: path.map { String($0.standardizingPath.drop { $0 == "/" }) })
    }

    private static func wordName(_ element: XMLPart.Element) -> String? {
        namespaces.contains(element.namespace) ? element.name : nil
    }

    /// Accepting an insertion leaves what is in it; everything else that records a change goes.
    private static func cut(_ element: XMLPart.Element, in part: XMLPart) throws -> XMLPart.Cut? {
        guard let tag = wordName(element) else { return nil }
        if unwrapped.contains(tag) { return .tags }
        guard removed.contains(tag) else { return nil }
        // Row, cell and paragraph-mark deletion require structural merges.
        let parent = element.parent.flatMap { wordName(part.elements[$0]) }
        if tag == "cellDel" || tag == "cellMerge" || (tag == "del" && ["trPr", "rPr"].contains(parent)) {
            throw MetadataError.unsupportedStructure(detail: "Structural Word revision")
        }
        return .element
    }
}
