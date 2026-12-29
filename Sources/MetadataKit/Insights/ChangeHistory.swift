import Foundation
import PDFKit

/// One change a file still records: a value that was replaced, text that was added or removed, a comment or note.
public struct Change: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        /// A document property such as Title or Producer.
        case property
        /// A line of page text.
        case text
        /// A form field's value.
        case formField
        /// A comment, note or other annotation on a page.
        case annotation
        /// The number of pages.
        case pageCount
        /// Tracked changes in a Word document.
        case insertion, deletion, replacement
        /// A comment in Word, where `place` is the text it is attached to, or in Excel, where it is the sheet and cell.
        case comment
        /// A comment on a slide, or a reply to one; `place` is the slide's number.
        case slideComment
        /// What a presenter wrote below a slide; `place` is the slide's number.
        case speakerNotes
        /// Someone the file names as a comment's author, without a comment of theirs.
        case commentAuthor
        /// Someone who edited a workbook or presentation, by the record it keeps of that; `date` is their last edit.
        case editRecord

        /// Something the file keeps beside its contents, rather than a change that can be shown.
        public var isNote: Bool { [.comment, .slideComment, .speakerNotes, .commentAuthor, .editRecord].contains(self) }
    }

    public let id: Int
    public let kind: Kind
    /// For PDFs, the revision that made it: 2 is the first update.
    public let revision: Int?
    /// Where: a property key, a page, slide or cell, a form field name, or the text around a tracked change.
    public let place: String
    public let before: String?
    public let after: String?
    public let author: String?
    public let date: Date?

    /// What was said and filled in matters more than which app saved it: the order to show and read changes in.
    public var importance: Int {
        [Kind.text, .formField, .replacement, .deletion, .insertion, .speakerNotes, .comment, .slideComment, .annotation,
         .commentAuthor, .editRecord, .pageCount, .property]
            .firstIndex(of: kind) ?? Int.max
    }
}

/// The changes a file keeps a record of.
public struct ChangeHistory: Equatable, Codable, Sendable {
    /// Revisions of a PDF, 1 when it was saved once; 0 for formats without revisions.
    public var revisions: Int
    public var changes: [Change]
    /// Word may contain formatting-only marks or changes in other parts that are absent from the preview.
    var totalChangeCount: Int? = nil
    public var recordedChangeCount: Int { totalChangeCount ?? changes.count }
    public var hasRecordedChanges: Bool { revisions > 1 || recordedChangeCount > 0 }
    /// What the file keeps beside its contents: comments, speaker notes, names from earlier comments, and who edited it.
    public var notes: [Change] { changes.filter(\.kind.isNote) }
    /// The recorded changes that aren't notes, such as tracked insertions.
    public var otherChangeCount: Int { max(0, recordedChangeCount - notes.count) }
    /// Earlier versions are still inside the file, so anyone can open them.
    public var earlierVersionsRecoverable: Bool { revisions > 1 }

    /// The history of a PDF or Word file, or the comments, notes and edit records in a workbook or presentation; nil for
    /// other formats and files that cannot be read.
    public static func read(_ url: URL) -> ChangeHistory? {
        switch url.pathExtension.lowercased() {
        case "pdf": PDFHistory.inspect(url).history
        case "docx", "docm", "dotx", "dotm": WordHistory.read(url)
        case let ext where OfficeReview.supports(pathExtension: ext): try? OfficeReview(contentsOf: url).history
        default: nil
        }
    }

    /// Long texts are cut so a single change stays readable.
    static func excerpt(_ text: String?, limit: Int = 300) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }
}

/// Opens each revision of a PDF on its own (each ends at an "%%EOF") and compares it with the one before.
enum PDFHistory {
    /// Lines of text per page compared; more than this is reported as one change per page.
    private static let maxLinesPerPage = 2000
    private static let maxChanges = 500
    private static let pageBudget = 8192

    struct Snapshot {
        var properties: [String: String] = [:]
        var pages: [[String]] = []
        var fields: [String: String] = [:]
        var fieldPages: [String: Int] = [:]
        var notes: [Note] = []
    }

    struct Note: Hashable {
        let page: Int
        let type: String
        let contents: String
        let author: String?
        let date: Date?
    }

    /// Compare adjacent snapshots once, retaining only the current snapshot and lightweight
    /// descriptors. Keep all revision boundaries even when the human-readable preview is capped.
    static func inspect(_ url: URL) -> (history: ChangeHistory?, versions: [HistoricalVersion]) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return (nil, []) }
        let ends = revisionEnds(in: data)
        guard !ends.isEmpty else { return (nil, []) }
        var remainingPages = pageBudget
        var changes: [Change] = []
        var versions: [HistoricalVersion] = []
        var previous: Snapshot?
        var count = 0
        for (index, end) in ends.enumerated() {
            guard !Task.isCancelled else { return (nil, []) }
            let valid = autoreleasepool {
                guard let doc = PDFDocument(data: data.prefix(end)), !doc.isLocked, doc.pageCount > 0 else { return false }
                if ends.count == 1 { return doc.page(at: 0) != nil }
                guard doc.pageCount <= remainingPages else { return false }
                remainingPages -= doc.pageCount
                let current = snapshot(doc)
                guard current.pages.count == doc.pageCount else { return false }
                let diff = previous.map { compare($0, current, revision: index + 1, startingAt: count) } ?? []
                count += diff.count
                changes.append(contentsOf: diff.prefix(maxChanges - changes.count))
                previous = current
                let attrs = doc.documentAttributes ?? [:]
                func text(_ key: PDFDocumentAttribute) -> String? {
                    guard let value = attrs[key] as? String, !value.isEmpty else { return nil }
                    return value
                }
                let date = attrs[PDFDocumentAttribute.modificationDateAttribute] as? Date
                    ?? attrs[PDFDocumentAttribute.creationDateAttribute] as? Date
                versions.append(HistoricalVersion(
                    id: "pdf-rev-\(index + 1)", index: index + 1, source: .pdfRevision,
                    role: index == 0 ? .original : (index == ends.count - 1 ? .current : .revision),
                    date: date, author: text(.authorAttribute), software: text(.producerAttribute) ?? text(.creatorAttribute),
                    title: text(.titleAttribute), pageCount: doc.pageCount, byteCount: end, changeCount: diff.count,
                    fileSuffix: "v\(index + 1)", byteEnd: end, cutoff: nil, acceptAllTrackedChanges: false
                ))
                return true
            }
            guard valid else { return (nil, []) }
        }
        return (ChangeHistory(revisions: ends.count, changes: changes, totalChangeCount: count), versions)
    }

    /// Whether `inspect` would find more than one revision. It opens them the same way but leaves their text
    /// alone, which is what takes long in a document with many pages.
    static func hasEarlierRevisions(_ data: Data) -> Bool {
        let ends = revisionEnds(in: data)
        guard ends.count > 1 else { return false }
        var remainingPages = pageBudget
        return ends.allSatisfy { end in
            autoreleasepool {
                guard !Task.isCancelled, let doc = PDFDocument(data: data.prefix(end)), !doc.isLocked, doc.pageCount > 0 else { return false }
                guard doc.pageCount <= remainingPages else { return false }
                remainingPages -= doc.pageCount
                return (0..<doc.pageCount).allSatisfy { !Task.isCancelled && doc.page(at: $0) != nil }
            }
        }
    }

    /// Whether the PDF as it opens now has a comment, or anything else someone wrote or signed on a page. Nil when it
    /// can't be read.
    static func hasComments(_ url: URL) -> Bool? {
        guard let document = PDFDocument(url: url), !document.isLocked else { return nil }
        for index in 0..<document.pageCount {
            guard !Task.isCancelled, let page = document.page(at: index) else { return nil }
            let isCommented = page.annotations.contains { annotation in
                !["Link", "Widget", "Popup"].contains(annotation.type ?? "")
                    && [annotation.contents, annotation.userName].contains { $0?.isEmpty == false }
            }
            if isCommented { return true }
        }
        return false
    }

    /// Where each genuine revision ends.
    /// - A linearized PDF's first-page section ends in "%%EOF" but is not a revision of its own, so it is skipped.
    /// - An ISO 32000-1 §7.5.8.4 hybrid-reference PDF (exported by Microsoft Word, LibreOffice, etc.) appends a
    ///   companion `xref 0 0 /XRefStm` trailer with a second "%%EOF" and zero new objects; both "%%EOF"s belong
    ///   to the same single revision, so the earlier incomplete boundary is merged into the complete one.
    static func revisionEnds(in data: Data) -> [Int] {
        let marker = Array("%%EOF".utf8)
        var rawEnds: [Int] = []
        data.withUnsafeBytes { bytes in
            // Allow cancellation even for a very large revision. Overlap by four bytes so a marker
            // split between searches is found exactly once.
            var from = 0
            while bytes.count - from >= marker.count, rawEnds.count <= 1024, !Task.isCancelled {
                let end = from + min(bytes.count - from, 1 << 20)
                let slice = UnsafeRawBufferPointer(rebasing: bytes[from..<end])
                if let next = PDFFile.find(marker, in: slice) {
                    from += next + marker.count
                    rawEnds.append(from)
                } else {
                    from = end - marker.count + 1
                }
            }
        }
        guard rawEnds.count <= 1024, !Task.isCancelled else { return [] }
        if let first = rawEnds.first, rawEnds.count > 1,
           data.prefix(min(first, 1024)).range(of: Data("/Linearized".utf8)) != nil,
           data.prefix(first - marker.count).suffix(128).split(whereSeparator: PDFParser.isWhite)
               .suffix(2).elementsEqual([Data("startxref".utf8), Data("0".utf8)]) {
            rawEnds.removeFirst()
        }
        guard rawEnds.count > 1 else { return rawEnds }
        // Verify all boundaries before opening even the first snapshot. Bound both
        // the parser's input copy and the cumulative bytes passed to PDFKit.
        guard data.count <= 256 << 20, let file = try? PDFFile(bytes: Array(data)) else { return [] }
        var merged: [Int] = []
        for end in rawEnds {
            guard !Task.isCancelled else { return [] }
            if let previous = merged.last,
               let offset = companionOffset(in: data[previous..<(end - marker.count)]),
               file.hybridCompanions[offset] == previous - marker.count {
                merged.removeLast()
            }
            merged.append(end)
        }
        // Never silently discard an ambiguous boundary and declare the history clean.
        guard merged.count <= 512 else { return [] }
        var remainingBytes = 512 << 20
        for end in merged {
            guard file.revisionMarkers.contains(end - marker.count), end <= remainingBytes else { return [] }
            remainingBytes -= end
        }
        return merged
    }

    private static func companionOffset(in delta: Data) -> Int? {
        // Bound speculative parsing even when a revision contains large binary streams.
        guard delta.count <= 64 * 1024 else { return nil }
        var p = PDFParser(Array(delta))
        guard let xref = p.token(), xref.text == "xref", p.expect("0"), p.expect("0"),
              p.expect("trailer"), let trailer = try? p.value().dict,
              let stream = trailer["XRefStm"]?.int, stream >= 0, stream < delta.startIndex,
              trailer.entries.allSatisfy({ ["Size", "Root", "Info", "Encrypt", "ID", "Prev", "XRefStm"].contains($0.key) }),
              p.expect("startxref"), let offset = p.integer(), offset == delta.startIndex + xref.start
        else { return nil }
        return p.b[p.i...].allSatisfy(PDFParser.isWhite) ? offset : nil
    }

    static func snapshot(_ document: PDFDocument) -> Snapshot {
        var snapshot = Snapshot()
        for (key, value) in document.documentAttributes ?? [:] {
            guard let key = key as? String else { continue }
            snapshot.properties[key] = text(value)
        }
        for index in 0..<document.pageCount {
            guard !Task.isCancelled, let page = document.page(at: index) else { break }
            let lines = (page.string ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            snapshot.pages.append(Array(lines.filter { !$0.isEmpty }.prefix(maxLinesPerPage)))
            for annotation in page.annotations {
                if annotation.type == "Widget", let name = annotation.fieldName {
                    if snapshot.fieldPages[name] == nil { snapshot.fieldPages[name] = index + 1 }
                    snapshot.fields[name] = annotation.widgetStringValue ?? annotation.buttonWidgetStateString
                } else if annotation.type != "Link" {
                    snapshot.notes.append(Note(page: index + 1, type: annotation.type ?? "", contents: annotation.contents ?? "",
                                               author: annotation.userName, date: annotation.modificationDate))
                }
            }
        }
        return snapshot
    }

    private static func text(_ value: Any) -> String {
        switch value {
        case let date as Date: ISO8601DateFormatter().string(from: date)
        case let list as [Any]: list.map { "\($0)" }.joined(separator: ", ")
        default: "\(value)"
        }
    }

    static func compare(_ old: Snapshot, _ new: Snapshot, revision: Int?, startingAt first: Int) -> [Change] {
        var changes: [Change] = []
        func add(_ kind: Change.Kind, _ place: String, _ before: String?, _ after: String?, author: String? = nil, date: Date? = nil) {
            changes.append(Change(id: first + changes.count, kind: kind, revision: revision, place: place,
                                  before: ChangeHistory.excerpt(before), after: ChangeHistory.excerpt(after), author: author, date: date))
        }
        for key in Set(old.properties.keys).union(new.properties.keys).sorted() where old.properties[key] != new.properties[key] {
            add(.property, key, old.properties[key], new.properties[key])
        }
        if old.pages.count != new.pages.count {
            add(.pageCount, "", "\(old.pages.count)", "\(new.pages.count)")
        }
        for page in 0..<min(old.pages.count, new.pages.count) {
            if Task.isCancelled { return [] }
            for (before, after) in lineChanges(old.pages[page], new.pages[page]) {
                add(.text, "\(page + 1)", before, after)
            }
        }
        for name in Set(old.fields.keys).union(new.fields.keys).sorted() where old.fields[name] != new.fields[name] {
            add(.formField, name, old.fields[name], new.fields[name])
        }
        let oldNotes = Set(old.notes), newNotes = Set(new.notes)
        for note in new.notes where !oldNotes.contains(note) {
            add(.annotation, "\(note.page)", nil, note.contents, author: note.author, date: note.date)
        }
        for note in old.notes where !newNotes.contains(note) {
            add(.annotation, "\(note.page)", note.contents, nil, author: note.author, date: note.date)
        }
        return changes
    }

    /// Lines removed and added between two versions of a page, a removed line paired with the line that
    /// took its place.
    static func lineChanges(_ old: [String], _ new: [String]) -> [(String?, String?)] {
        guard old != new else { return [] }
        // Pair within the same run of edits. The anchor is the number of unchanged
        // lines before each edit, independent of earlier insertions and deletions.
        let difference = new.difference(from: old)
        var deletions = [(anchor: Int, line: String)]()
        var additions = [(anchor: Int, line: String)]()
        for edit in difference.removals {
            if case let .remove(offset, line, _) = edit {
                deletions.append((offset - deletions.count, line))
            }
        }
        for edit in difference.insertions {
            if case let .insert(offset, line, _) = edit {
                additions.append((offset - additions.count, line))
            }
        }
        var result: [(String?, String?)] = []
        var remaining = additions[...]
        for removed in deletions {
            while let added = remaining.first, added.anchor < removed.anchor {
                result.append((nil, added.line))
                remaining = remaining.dropFirst()
            }
            if let added = remaining.first, added.anchor == removed.anchor {
                result.append((removed.line, added.line))
                remaining = remaining.dropFirst()
            } else {
                result.append((removed.line, nil))
            }
        }
        result.append(contentsOf: remaining.map { (nil, $0.line) })
        return result
    }
}

private extension PDFAnnotation {
    var buttonWidgetStateString: String? {
        widgetFieldType == .button ? (buttonWidgetState == .onState ? "On" : "Off") : nil
    }
}
