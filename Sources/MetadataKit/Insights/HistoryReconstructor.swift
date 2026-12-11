import Foundation
import PDFKit

/// A reconstructable historical version of a file, such as an earlier PDF incremental revision
/// or a Word document state before (or partway through) tracked changes.
public struct HistoricalVersion: Identifiable, Hashable, Sendable {
    public enum SourceKind: String, Sendable {
        case pdfRevision
        case wordState
    }

    public enum Role: String, Sendable {
        /// The earliest recoverable version before subsequent edits.
        case original
        /// An intermediate saved revision or editing milestone.
        case revision
        /// The latest / current state of the document.
        case current
    }

    public let id: String
    /// 1-based chronological index (1 = oldest).
    public let index: Int
    public let source: SourceKind
    public let role: Role
    public let date: Date?
    public let author: String?
    public let software: String?
    public let title: String?
    public let pageCount: Int?
    public let byteCount: Int?
    /// Number of changes introduced compared to the previous version.
    public let changeCount: Int
    /// Filename suffix used when saving a copy (e.g. "v1", "original", "current").
    public let fileSuffix: String

    /// Internal reconstruction parameters.
    let byteEnd: Int?
    let cutoff: Date?
    let acceptAllTrackedChanges: Bool

    public var isCurrent: Bool { role == .current }
}

/// Property-level change between two reconstructed versions.
public struct VersionPropertyDiff: Identifiable, Hashable, Sendable {
    public let id: String
    public let key: String
    public let before: String?
    public let after: String?
}

/// Structured diff between two PDF versions.
public struct PDFVersionDiff: Equatable, Sendable {
    public let oldPageCount: Int
    public let newPageCount: Int
    public let changes: [Change]
    public let propertyDiffs: [VersionPropertyDiff]
    /// 1-based page numbers with detected text, form field, annotation, or page-count changes.
    public let changedPages: Set<Int>
    /// Map from change ID to 1-based page number when the change maps to a specific page.
    public let changePages: [Int: Int]
}

/// Structured paragraph- and run-level diff between two Word `.docx` versions.
public struct WordVersionDiff: Equatable, Sendable {
    public struct Segment: Identifiable, Hashable, Sendable {
        public enum Kind: String, Sendable { case unchanged, removed, added }
        public let id: Int
        public let kind: Kind
        public let text: String
        public let author: String?
        public let date: Date?
    }

    public struct CommentItem: Identifiable, Hashable, Sendable {
        public let id: String
        public let anchor: String
        public let text: String
        public let author: String?
        public let date: Date?
    }

    public struct ParagraphDiff: Identifiable, Hashable, Sendable {
        public let id: Int
        public let segments: [Segment]
        public let beforeText: String
        public let afterText: String
        public let hasChanges: Bool
        public let comments: [CommentItem]
    }

    public let paragraphs: [ParagraphDiff]
    public let changes: [Change]
    public let changedParagraphCount: Int
    public let insertionCount: Int
    public let deletionCount: Int
    public let commentCount: Int
}

/// Enumerates, reconstructs, and diffs historical versions stored inside PDF and Word files.
public enum HistoryReconstructor {
    private static let wordExtensions: Set<String> = ["docx", "docm", "dotx", "dotm"]

    /// Whether this file type supports historical version reconstruction.
    public static func supports(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "pdf" || wordExtensions.contains(ext)
    }

    /// Lists every reconstructable version in chronological order (oldest first).
    /// Returns an empty array when the file has no earlier versions or tracked edits.
    public static func versions(in url: URL) -> [HistoricalVersion] {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return pdfVersions(in: url) }
        if wordExtensions.contains(ext) { return wordVersions(in: url) }
        return []
    }

    /// Reconstructs a standalone, openable file copy for the requested historical version.
    public static func reconstruct(_ version: HistoricalVersion, from url: URL) throws -> Data {
        switch version.source {
        case .pdfRevision:
            let data = try Data(contentsOf: url)
            guard let end = version.byteEnd, end > 0, end <= data.count else {
                throw MetadataError.malformed(detail: "PDF revision boundary out of range")
            }
            let slice = Data(data.prefix(end))
            guard PDFDocument(data: slice) != nil else {
                throw MetadataError.malformed(detail: "Reconstructed PDF revision could not be opened")
            }
            return slice
        case .wordState:
            let bytes = try [UInt8](Data(contentsOf: url))
            let rebuilt = try WordReconstructor.reconstruct(
                bytes,
                cutoff: version.cutoff,
                acceptAll: version.acceptAllTrackedChanges
            )
            return Data(rebuilt)
        }
    }

    /// Compares any two reconstructed PDF versions and identifies changed text, form fields, annotations,
    /// metadata properties, and affected pages.
    public static func diffPDF(from oldData: Data, to newData: Data) -> PDFVersionDiff? {
        guard let oldDoc = PDFDocument(data: oldData), let newDoc = PDFDocument(data: newData) else { return nil }
        let oldSnap = PDFHistory.snapshot(oldDoc)
        let newSnap = PDFHistory.snapshot(newDoc)
        let changes = PDFHistory.compare(oldSnap, newSnap, revision: nil, startingAt: 0)

        var fieldToPage: [String: Int] = [:]
        for doc in [newDoc, oldDoc] {
            for p in 0..<doc.pageCount {
                guard let page = doc.page(at: p) else { continue }
                for ann in page.annotations where ann.type == "Widget" {
                    if let name = ann.fieldName, fieldToPage[name] == nil {
                        fieldToPage[name] = p + 1
                    }
                }
            }
        }

        var changedPages = Set<Int>()
        var changePages: [Int: Int] = [:]
        var propertyDiffs: [VersionPropertyDiff] = []

        for change in changes {
            switch change.kind {
            case .property:
                propertyDiffs.append(VersionPropertyDiff(
                    id: "\(change.id)-\(change.place)",
                    key: change.place,
                    before: change.before,
                    after: change.after
                ))
            case .text, .annotation:
                if let page = Int(change.place) {
                    changedPages.insert(page)
                    changePages[change.id] = page
                }
            case .formField:
                if let page = fieldToPage[change.place] {
                    changedPages.insert(page)
                    changePages[change.id] = page
                }
            case .pageCount:
                let lo = min(oldDoc.pageCount, newDoc.pageCount)
                let hi = max(oldDoc.pageCount, newDoc.pageCount)
                if hi > lo {
                    for p in (lo + 1)...hi { changedPages.insert(p) }
                    changePages[change.id] = lo + 1
                }
            default:
                break
            }
        }

        return PDFVersionDiff(
            oldPageCount: oldDoc.pageCount,
            newPageCount: newDoc.pageCount,
            changes: changes,
            propertyDiffs: propertyDiffs,
            changedPages: changedPages,
            changePages: changePages
        )
    }

    /// Computes a full paragraph-by-paragraph and run-level diff between two reconstructed Word versions.
    public static func diffWord(url: URL, from oldVersion: HistoricalVersion, to newVersion: HistoricalVersion) -> WordVersionDiff? {
        guard let bytes = try? [UInt8](Data(contentsOf: url)),
              let zip = try? ZipArchive(bytes: bytes),
              let docBytes = try? zip.read("word/document.xml") else { return nil }
        let parsed = WordDiffReader.parse(Data(docBytes))
        let comments = (try? zip.read("word/comments.xml")).flatMap { $0 }.map { WordCommentTable.parse(Data($0)) } ?? [:]

        func accepted(_ mark: WordDiffReader.Mark, in version: HistoricalVersion) -> Bool {
            if version.acceptAllTrackedChanges { return true }
            guard let cutoff = version.cutoff, let date = mark.date else { return false }
            return date <= cutoff
        }

        func visible(_ mark: WordDiffReader.Mark?, in version: HistoricalVersion) -> Bool {
            guard let mark else { return true }
            let isAccepted = accepted(mark, in: version)
            switch mark.kind {
            case .insertion: return isAccepted
            case .deletion: return !isAccepted
            }
        }

        var paragraphs: [WordVersionDiff.ParagraphDiff] = []
        var changes: [Change] = []
        var changedParagraphCount = 0
        var insertionCount = 0
        var deletionCount = 0
        var seenCommentIDs = Set<String>()

        for (pIdx, para) in parsed.paragraphs.enumerated() {
            var segments: [WordVersionDiff.Segment] = []
            var beforeParts: [String] = []
            var afterParts: [String] = []
            var hasChanges = false

            for run in para.runs where !run.text.isEmpty {
                let inOld = visible(run.mark, in: oldVersion)
                let inNew = visible(run.mark, in: newVersion)
                if inOld { beforeParts.append(run.text) }
                if inNew { afterParts.append(run.text) }
                guard inOld || inNew else { continue }
                let kind: WordVersionDiff.Segment.Kind = switch (inOld, inNew) {
                case (true, true): .unchanged
                case (true, false): .removed
                case (false, true): .added
                case (false, false): .unchanged
                }
                if kind != .unchanged { hasChanges = true }
                if kind == .added { insertionCount += 1 }
                if kind == .removed { deletionCount += 1 }
                if let last = segments.last, last.kind == kind, last.author == run.mark?.author, last.date == run.mark?.date {
                    segments[segments.count - 1] = WordVersionDiff.Segment(
                        id: last.id, kind: last.kind, text: last.text + run.text, author: last.author, date: last.date
                    )
                } else {
                    segments.append(WordVersionDiff.Segment(
                        id: segments.count, kind: kind, text: run.text, author: run.mark?.author, date: run.mark?.date
                    ))
                }
            }

            let paraComments: [WordVersionDiff.CommentItem] = para.commentIDs.compactMap { cid in
                guard seenCommentIDs.insert(cid).inserted, let c = comments[cid] else { return nil }
                return WordVersionDiff.CommentItem(
                    id: cid,
                    anchor: parsed.commentAnchors[cid] ?? "",
                    text: c.text,
                    author: c.author,
                    date: c.date
                )
            }

            let beforeText = beforeParts.joined()
            let afterText = afterParts.joined()
            if beforeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && afterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && paraComments.isEmpty {
                continue
            }

            if hasChanges { changedParagraphCount += 1 }
            let paragraphID = paragraphs.count
            paragraphs.append(WordVersionDiff.ParagraphDiff(
                id: paragraphID,
                segments: segments,
                beforeText: beforeText,
                afterText: afterText,
                hasChanges: hasChanges,
                comments: paraComments
            ))

            // Build change entries linked to this paragraph index (`place` holds excerpt; `revision` holds paragraphID).
            var sIdx = 0
            while sIdx < segments.count {
                let seg = segments[sIdx]
                guard seg.kind != .unchanged else { sIdx += 1; continue }
                if seg.kind == .removed, sIdx + 1 < segments.count,
                   segments[sIdx + 1].kind == .added,
                   segments[sIdx + 1].author == seg.author {
                    changes.append(Change(
                        id: changes.count, kind: .replacement, revision: paragraphID,
                        place: ChangeHistory.excerpt(beforeText, limit: 120) ?? "",
                        before: ChangeHistory.excerpt(seg.text),
                        after: ChangeHistory.excerpt(segments[sIdx + 1].text),
                        author: seg.author, date: seg.date
                    ))
                    sIdx += 2
                    continue
                }
                changes.append(Change(
                    id: changes.count,
                    kind: seg.kind == .removed ? .deletion : .insertion,
                    revision: paragraphID,
                    place: ChangeHistory.excerpt(beforeText.isEmpty ? afterText : beforeText, limit: 120) ?? "",
                    before: seg.kind == .removed ? ChangeHistory.excerpt(seg.text) : nil,
                    after: seg.kind == .added ? ChangeHistory.excerpt(seg.text) : nil,
                    author: seg.author, date: seg.date
                ))
                sIdx += 1
            }

            for comment in paraComments {
                changes.append(Change(
                    id: changes.count, kind: .comment, revision: paragraphID,
                    place: ChangeHistory.excerpt(comment.anchor, limit: 120) ?? "",
                    before: nil, after: ChangeHistory.excerpt(comment.text),
                    author: comment.author, date: comment.date
                ))
            }
            _ = pIdx
        }

        return WordVersionDiff(
            paragraphs: paragraphs,
            changes: changes,
            changedParagraphCount: changedParagraphCount,
            insertionCount: insertionCount,
            deletionCount: deletionCount,
            commentCount: seenCommentIDs.count
        )
    }

    // MARK: - PDF Versions

    private static func pdfVersions(in url: URL) -> [HistoricalVersion] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let ends = PDFHistory.revisionEnds(in: data)
        var valid: [(end: Int, doc: PDFDocument, snapshot: PDFHistory.Snapshot)] = []
        var prevEnd = 0
        for end in ends {
            if let doc = PDFDocument(data: data.prefix(end)) {
                let snap = PDFHistory.snapshot(doc)
                if let last = valid.last {
                    let delta = data[prevEnd..<end]
                    let diffCount = PDFHistory.compare(last.snapshot, snap, revision: nil, startingAt: 0).count
                    // Collapse empty no-op trailers (no new objects and zero content/metadata differences).
                    if diffCount == 0 && !PDFHistory.containsIndirectObject(delta) {
                        valid[valid.count - 1] = (end, doc, snap)
                        prevEnd = end
                        continue
                    }
                }
                valid.append((end, doc, snap))
            }
            prevEnd = end
        }
        guard valid.count > 1 else { return [] }

        var result: [HistoricalVersion] = []
        for (i, item) in valid.enumerated() {
            let attrs = item.doc.documentAttributes ?? [:]
            let modDate = attrs[PDFDocumentAttribute.modificationDateAttribute] as? Date
            let createDate = attrs[PDFDocumentAttribute.creationDateAttribute] as? Date
            let author = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?.nonEmpty
            let producer = (attrs[PDFDocumentAttribute.producerAttribute] as? String)?.nonEmpty
            let creator = (attrs[PDFDocumentAttribute.creatorAttribute] as? String)?.nonEmpty
            let title = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?.nonEmpty
            let changeCount = i == 0 ? 0 : PDFHistory.compare(valid[i - 1].snapshot, item.snapshot, revision: i + 1, startingAt: 0).count
            let role: HistoricalVersion.Role = if i == 0 {
                .original
            } else if i == valid.count - 1 {
                .current
            } else {
                .revision
            }
            result.append(HistoricalVersion(
                id: "pdf-rev-\(i + 1)",
                index: i + 1,
                source: .pdfRevision,
                role: role,
                date: modDate ?? createDate,
                author: author,
                software: producer ?? creator,
                title: title,
                pageCount: item.doc.pageCount,
                byteCount: item.end,
                changeCount: changeCount,
                fileSuffix: "v\(i + 1)",
                byteEnd: item.end,
                cutoff: nil,
                acceptAllTrackedChanges: false
            ))
        }
        return result
    }

    // MARK: - Word Versions

    private static func wordVersions(in url: URL) -> [HistoricalVersion] {
        guard let bytes = try? [UInt8](Data(contentsOf: url)),
              let zip = try? ZipArchive(bytes: bytes),
              let docBytes = try? zip.read("word/document.xml") else { return [] }
        let parsed = WordDiffReader.parse(Data(docBytes))
        let trackedRuns = parsed.paragraphs.flatMap(\.runs).filter { $0.mark != nil && !$0.text.isEmpty }
        guard !trackedRuns.isEmpty else { return [] }

        // Group dated tracked changes into chronological editing stages (same author within 5 min = one burst).
        struct Stage {
            var author: String?
            var latestDate: Date
            var count: Int
        }
        let dated = trackedRuns.compactMap { run -> (date: Date, author: String?)? in
            guard let date = run.mark?.date else { return nil }
            return (date, run.mark?.author)
        }.sorted { $0.date < $1.date }

        var stages: [Stage] = []
        for item in dated {
            if let last = stages.last,
               last.author == item.author,
               item.date.timeIntervalSince(last.latestDate) <= 300 {
                stages[stages.count - 1].latestDate = item.date
                stages[stages.count - 1].count += 1
            } else {
                stages.append(Stage(author: item.author, latestDate: item.date, count: 1))
            }
        }

        // Read core properties for original metadata attribution when present.
        let props = (try? OOXML.read(bytes)) ?? []
        let originalAuthor = props.first { $0.name == "Author" && !$0.value.isEmpty }?.value
        let originalDate = props.first { $0.name == "CreateDate" && !$0.value.isEmpty }.flatMap { DateText.parse($0.value) }
        let title = props.first { $0.name == "Title" && !$0.value.isEmpty }?.value
        let software = props.first { $0.name == "Application" && !$0.value.isEmpty }?.value
        let lastEditor = props.first { $0.name == "LastModifiedBy" && !$0.value.isEmpty }?.value
        let modDate = props.first { $0.name == "ModifyDate" && !$0.value.isEmpty }.flatMap { DateText.parse($0.value) }

        var versions: [HistoricalVersion] = [
            HistoricalVersion(
                id: "word-original",
                index: 1,
                source: .wordState,
                role: .original,
                date: originalDate,
                author: originalAuthor,
                software: software,
                title: title,
                pageCount: nil,
                byteCount: nil,
                changeCount: 0,
                fileSuffix: "original",
                byteEnd: nil,
                cutoff: nil,
                acceptAllTrackedChanges: false
            ),
        ]

        // Add intermediate checkpoints if there are 2+ distinct dated bursts (cap at 6 intermediates).
        if stages.count >= 2 {
            let intermediates = Array(stages.dropLast().prefix(6))
            for stage in intermediates {
                let idx = versions.count + 1
                versions.append(HistoricalVersion(
                    id: "word-stage-\(idx)",
                    index: idx,
                    source: .wordState,
                    role: .revision,
                    date: stage.latestDate,
                    author: stage.author,
                    software: software,
                    title: title,
                    pageCount: nil,
                    byteCount: nil,
                    changeCount: stage.count,
                    fileSuffix: "v\(idx)",
                    byteEnd: nil,
                    cutoff: stage.latestDate,
                    acceptAllTrackedChanges: false
                ))
            }
        }

        let finalIndex = versions.count + 1
        let finalChanges = stages.count >= 2 ? (stages.last?.count ?? trackedRuns.count) : trackedRuns.count
        versions.append(HistoricalVersion(
            id: "word-current",
            index: finalIndex,
            source: .wordState,
            role: .current,
            date: stages.last?.latestDate ?? modDate,
            author: stages.last?.author ?? lastEditor ?? originalAuthor,
            software: software,
            title: title,
            pageCount: nil,
            byteCount: nil,
            changeCount: finalChanges,
            fileSuffix: "clean",
            byteEnd: nil,
            cutoff: nil,
            acceptAllTrackedChanges: true
        ))
        return versions
    }
}

// MARK: - Word Reconstruction Engine

/// Reconstructs a clean, valid Word `.docx` file at a historical point in time by selectively accepting
/// or rejecting tracked insertions (`w:ins`), deletions (`w:del`), moves, and property changes while leaving
/// every untouched ZIP part byte-identical.
enum WordReconstructor {
    private static let insertTags: Set<String> = ["w:ins", "w:moveTo"]
    private static let deleteTags: Set<String> = ["w:del", "w:moveFrom"]
    private static let rangeMarkers: Set<String> = [
        "w:moveFromRangeStart", "w:moveFromRangeEnd", "w:moveToRangeStart", "w:moveToRangeEnd",
        "w:commentRangeStart", "w:commentRangeEnd",
        "w:customXmlInsRangeStart", "w:customXmlInsRangeEnd", "w:customXmlDelRangeStart", "w:customXmlDelRangeEnd",
    ]
    private static let propChangeTags: Set<String> = [
        "w:rPrChange", "w:pPrChange", "w:sectPrChange", "w:tblPrChange", "w:tblPrExChange",
        "w:trPrChange", "w:tcPrChange", "w:tblGridChange", "w:numberingChange",
    ]
    private static let commentParts = [
        "word/comments.xml", "word/commentsExtended.xml", "word/commentsIds.xml",
        "word/commentsExtensible.xml", "word/people.xml",
    ]

    static func reconstruct(_ bytes: [UInt8], cutoff: Date?, acceptAll: Bool) throws -> [UInt8] {
        if acceptAll {
            return try WordCleaner.clean(bytes)
        }
        let zip = try ZipArchive(bytes: bytes)
        var replacements: [String: [UInt8]] = [:]

        for entry in zip.entries where entry.name.hasPrefix("word/") && entry.name.hasSuffix(".xml")
            && !commentParts.contains(entry.name) {
            guard let data = try zip.read(entry.name), let text = String(bytes: data, encoding: .utf8) else { continue }
            if entry.name == "word/settings.xml", text.contains("trackRevisions") {
                let updated = try disableTrackRevisions(Data(data))
                if updated != data { replacements[entry.name] = updated }
                continue
            }
            guard ["w:ins ", "w:ins>", "w:del ", "w:del>", "w:moveFrom", "w:moveTo", "Change", "w:comment"]
                .contains(where: text.contains) else { continue }
            let rebuilt = try rebuildPart(Data(data), cutoff: cutoff)
            if rebuilt != data { replacements[entry.name] = rebuilt }
        }

        let gone = Set(commentParts.filter { zip.entry(named: $0) != nil })
        if !gone.isEmpty {
            if let rels = try zip.read("word/_rels/document.xml.rels") {
                replacements["word/_rels/document.xml.rels"] = try removeRelationships(to: gone, in: Data(rels))
            }
            if let types = try zip.read("[Content_Types].xml") {
                replacements["[Content_Types].xml"] = try removeOverrides(for: gone, in: Data(types))
            }
        }

        guard !replacements.isEmpty || !gone.isEmpty else { return bytes }
        return try zip.patched(replacements, removing: gone)
    }

    private static func rebuildPart(_ data: Data, cutoff: Date?) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        if let root = document.rootElement() {
            transform(root, cutoff: cutoff)
        }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }

    private static func isAccepted(_ element: XMLElement, cutoff: Date?) -> Bool {
        guard let cutoff else { return false }
        guard let dateStr = element.attribute(forName: "w:date")?.stringValue,
              let date = WordHistory.date(dateStr) else { return false }
        return date <= cutoff
    }

    private static func transform(_ element: XMLElement, cutoff: Date?) {
        var index = 0
        while index < element.childCount {
            guard let child = element.child(at: index) as? XMLElement, let name = child.name else {
                index += 1
                continue
            }

            if rangeMarkers.contains(name) || (name == "w:r" && containsCommentReference(child)) {
                element.removeChild(at: index)
            } else if insertTags.contains(name) {
                if isAccepted(child, cutoff: cutoff) {
                    transform(child, cutoff: cutoff)
                    let content = (child.children ?? []).compactMap { $0.copy() as? XMLNode }
                    element.removeChild(at: index)
                    element.insertChildren(content, at: index)
                    index += content.count
                } else {
                    // Reject insertion: remove the inserted content completely.
                    element.removeChild(at: index)
                }
            } else if deleteTags.contains(name) {
                if isAccepted(child, cutoff: cutoff) {
                    // Accept deletion: remove deleted content.
                    element.removeChild(at: index)
                } else {
                    // Reject deletion: restore deleted runs by turning w:delText back into w:t!
                    transform(child, cutoff: cutoff)
                    restoreDeletedTextTags(in: child)
                    let content = (child.children ?? []).compactMap { $0.copy() as? XMLNode }
                    element.removeChild(at: index)
                    element.insertChildren(content, at: index)
                    index += content.count
                }
            } else if propChangeTags.contains(name) {
                if !isAccepted(child, cutoff: cutoff),
                   let parentName = element.name,
                   let prior = (child.children ?? []).compactMap({ $0 as? XMLElement }).first(where: { $0.name == parentName }) {
                    // Restore historical formatting from prior *Pr child inside *PrChange.
                    let restoredChildren = (prior.children ?? []).compactMap { $0.copy() as? XMLNode }
                    element.setChildren(restoredChildren)
                    return
                } else {
                    element.removeChild(at: index)
                }
            } else {
                transform(child, cutoff: cutoff)
                index += 1
            }
        }
    }

    /// Converts `<w:delText>` → `<w:t>` and `<w:delInstrText>` → `<w:instrText>` when restoring rejected deletions.
    private static func restoreDeletedTextTags(in element: XMLElement) {
        if element.name == "w:delText" {
            element.name = "w:t"
        } else if element.name == "w:delInstrText" {
            element.name = "w:instrText"
        }
        for child in element.children ?? [] {
            if let el = child as? XMLElement {
                restoreDeletedTextTags(in: el)
            }
        }
    }

    private static func disableTrackRevisions(_ data: Data) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        if let root = document.rootElement() {
            for el in root.elements(forName: "w:trackRevisions") { el.detach() }
        }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }

    private static func containsCommentReference(_ run: XMLElement) -> Bool {
        (run.children ?? []).contains { ($0 as? XMLElement)?.name == "w:commentReference" }
    }

    private static func removeRelationships(to parts: Set<String>, in data: Data) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        for element in document.rootElement()?.elements(forName: "Relationship") ?? [] {
            if let target = element.attribute(forName: "Target")?.stringValue, parts.contains("word/" + target) {
                element.detach()
            }
        }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }

    private static func removeOverrides(for parts: Set<String>, in data: Data) throws -> [UInt8] {
        let document = try XMLDocument(data: data, options: [.nodePreserveAll])
        for element in document.rootElement()?.elements(forName: "Override") ?? [] {
            if let name = element.attribute(forName: "PartName")?.stringValue, parts.contains(String(name.dropFirst())) {
                element.detach()
            }
        }
        return [UInt8](document.xmlData(options: [.nodePreserveAll]))
    }
}

// MARK: - Word Diff XML Readers

private final class WordDiffReader: NSObject, XMLParserDelegate {
    struct Mark {
        enum Kind { case insertion, deletion }
        let kind: Kind
        let author: String?
        let date: Date?
    }

    struct Run {
        var text: String
        let mark: Mark?
    }

    struct Paragraph {
        var runs: [Run] = []
        var commentIDs: [String] = []
    }

    private(set) var paragraphs: [Paragraph] = []
    private(set) var commentAnchors: [String: String] = [:]
    private var current = Paragraph()
    private var markStack: [Mark] = []
    private var inText = false
    private var openComments: [String] = []
    private var inParagraph = false

    private var activeMark: Mark? { markStack.last }

    static func parse(_ data: Data) -> WordDiffReader {
        let reader = WordDiffReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        switch element {
        case "w:p":
            inParagraph = true
            current = Paragraph()
        case "w:ins", "w:moveTo":
            markStack.append(Mark(kind: .insertion, author: attributes["w:author"], date: WordHistory.date(attributes["w:date"])))
        case "w:del", "w:moveFrom":
            markStack.append(Mark(kind: .deletion, author: attributes["w:author"], date: WordHistory.date(attributes["w:date"])))
        case "w:t", "w:delText":
            inText = true
            guard inParagraph else { return }
            let mark = activeMark
            if let last = current.runs.last, last.mark?.kind == mark?.kind, last.mark?.author == mark?.author,
               last.mark?.date == mark?.date {
                return
            }
            current.runs.append(Run(text: "", mark: mark))
        case "w:tab":
            if inParagraph { appendLiteral("\t") }
        case "w:br":
            if inParagraph { appendLiteral("\n") }
        case "w:commentRangeStart":
            if let id = attributes["w:id"] {
                openComments.append(id)
                commentAnchors[id] = ""
                if inParagraph && !current.commentIDs.contains(id) {
                    current.commentIDs.append(id)
                }
            }
        case "w:commentRangeEnd":
            if let id = attributes["w:id"] { openComments.removeAll { $0 == id } }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        switch element {
        case "w:p":
            paragraphs.append(current)
            inParagraph = false
        case "w:ins", "w:moveTo", "w:del", "w:moveFrom":
            if !markStack.isEmpty { markStack.removeLast() }
        case "w:t", "w:delText":
            inText = false
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inText, inParagraph, !current.runs.isEmpty else { return }
        current.runs[current.runs.count - 1].text += string
        for id in openComments { commentAnchors[id, default: ""] += string }
    }

    private func appendLiteral(_ s: String) {
        let mark = activeMark
        if let last = current.runs.last, last.mark?.kind == mark?.kind, last.mark?.author == mark?.author,
           last.mark?.date == mark?.date {
            current.runs[current.runs.count - 1].text += s
        } else {
            current.runs.append(Run(text: s, mark: mark))
        }
    }
}

private final class WordCommentTable: NSObject, XMLParserDelegate {
    struct Comment {
        let author: String?
        let date: Date?
        var text = ""
    }

    private var comments: [String: Comment] = [:]
    private var currentID: String?
    private var inText = false

    static func parse(_ data: Data) -> [String: Comment] {
        let reader = WordCommentTable()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.comments
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        switch element {
        case "w:comment":
            currentID = attributes["w:id"]
            if let id = currentID {
                comments[id] = Comment(author: attributes["w:author"], date: WordHistory.date(attributes["w:date"]))
            }
        case "w:p":
            if let id = currentID, comments[id]?.text.isEmpty == false { comments[id]?.text += "\n" }
        case "w:t": inText = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "w:t" { inText = false }
        if element == "w:comment" { currentID = nil }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inText, let id = currentID else { return }
        comments[id]?.text += string
    }
}
