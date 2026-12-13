import Foundation
import PDFKit

/// One change a file still records: a value that was replaced, text that was added or removed, a comment.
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
        /// A Word comment; `place` is the text it is attached to.
        case comment
    }

    public let id: Int
    public let kind: Kind
    /// For PDFs, the revision that made it: 2 is the first update.
    public let revision: Int?
    /// Where: a property key, a page number, a form field name, or the text around a tracked change.
    public let place: String
    public let before: String?
    public let after: String?
    public let author: String?
    public let date: Date?

    /// What was said and filled in matters more than which app saved it: the order to show and read changes in.
    public var importance: Int {
        [Kind.text, .formField, .replacement, .deletion, .insertion, .comment, .annotation, .pageCount, .property]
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
    /// Earlier versions are still inside the file, so anyone can open them.
    public var earlierVersionsRecoverable: Bool { revisions > 1 }

    /// The history of a PDF or Word file, or nil for other formats and files that cannot be read.
    public static func read(_ url: URL) -> ChangeHistory? {
        switch url.pathExtension.lowercased() {
        case "pdf": PDFHistory.inspect(url).history
        case "docx", "docm", "dotx", "dotm": WordHistory.read(url)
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
        guard !ends.isEmpty, ends.count <= 512 else { return (nil, []) }
        var changes: [Change] = []
        var versions: [HistoricalVersion] = []
        var previous: Snapshot?
        var count = 0
        for (index, end) in ends.enumerated() {
            guard !Task.isCancelled else { return (nil, []) }
            let valid = autoreleasepool {
                guard let doc = PDFDocument(data: data.prefix(end)), !doc.isLocked, doc.pageCount > 0 else { return false }
                if ends.count == 1 { return doc.page(at: 0) != nil }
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

    /// Where each genuine revision ends.
    /// - A linearized PDF's first-page section ends in "%%EOF" but is not a revision of its own, so it is skipped.
    /// - An ISO 32000-1 §7.5.8.4 hybrid-reference PDF (exported by Microsoft Word, LibreOffice, etc.) appends a
    ///   companion `xref 0 0 /XRefStm` trailer with a second "%%EOF" and zero new objects; both "%%EOF"s belong
    ///   to the same single revision, so the earlier incomplete boundary is merged into the complete one.
    static func revisionEnds(in data: Data) -> [Int] {
        let marker = Array("%%EOF".utf8)
        var rawEnds: [Int] = []
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + marker.count <= bytes.count {
                if bytes[i] == marker.first, bytes[i..<i + marker.count].elementsEqual(marker) {
                    rawEnds.append(i + marker.count)
                    if rawEnds.count > 1024 { return }
                }
                if i % 65536 == 0 && Task.isCancelled { return }
                i += 1
            }
        }
        guard rawEnds.count <= 1024, !Task.isCancelled else { return [] }
        if let first = rawEnds.first, rawEnds.count > 1,
           data.prefix(first).range(of: Data("/Linearized".utf8)) != nil {
            rawEnds.removeFirst()
        }
        // Collapse hybrid-reference companion trailers (/XRefStm with zero indirect objects added).
        var merged: [Int] = []
        for end in rawEnds {
            if let prev = merged.last {
                let delta = data[prev..<end]
                if !containsIndirectObject(delta), delta.range(of: Data("/XRefStm".utf8)) != nil {
                    merged[merged.count - 1] = end
                    continue
                }
            }
            merged.append(end)
        }
        return merged
    }

    private static let indirectObjectRegex = try? NSRegularExpression(pattern: "(?:^|[\\r\\n\\s])\\d+\\s+\\d+\\s+obj\\b")

    /// True if a raw PDF byte slice declares at least one indirect object (`N G obj`).
    static func containsIndirectObject(_ slice: Data.SubSequence) -> Bool {
        guard let latin1 = String(data: Data(slice), encoding: .isoLatin1) else { return true }
        let ns = latin1 as NSString
        return indirectObjectRegex?.firstMatch(in: latin1, range: NSRange(location: 0, length: ns.length)) != nil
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
