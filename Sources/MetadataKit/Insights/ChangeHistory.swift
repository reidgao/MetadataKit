import Foundation
import PDFKit

/// One change a file still records: a value that was replaced, text that was added or removed, a comment.
public struct Change: Identifiable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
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
public struct ChangeHistory: Equatable, Sendable {
    /// Revisions of a PDF, 1 when it was saved once; 0 for formats without revisions.
    public var revisions: Int
    public var changes: [Change]
    /// Earlier versions are still inside the file, so anyone can open them.
    public var earlierVersionsRecoverable: Bool { revisions > 1 }

    /// The history of a PDF or Word file, or nil for other formats and files that cannot be read.
    public static func read(_ url: URL) -> ChangeHistory? {
        switch url.pathExtension.lowercased() {
        case "pdf": PDFHistory.read(url)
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
        var notes: [Note] = []
    }

    struct Note: Hashable {
        let page: Int
        let type: String
        let contents: String
        let author: String?
        let date: Date?
    }

    static func read(_ url: URL) -> ChangeHistory? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let ends = revisionEnds(in: data)
        let snapshots = ends.compactMap { end in PDFDocument(data: data.prefix(end)).map(snapshot) }
        guard !snapshots.isEmpty else { return nil }
        var changes: [Change] = []
        for (index, pair) in zip(snapshots, snapshots.dropFirst()).enumerated() {
            changes += compare(pair.0, pair.1, revision: index + 2, startingAt: changes.count)
            if changes.count > maxChanges { break }
        }
        return ChangeHistory(revisions: snapshots.count, changes: Array(changes.prefix(maxChanges)))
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
                if bytes[i] == marker[0], Array(bytes[i..<i + marker.count]) == marker { rawEnds.append(i + marker.count) }
                i += 1
            }
        }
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

    private static let indirectObjectRegex = try! NSRegularExpression(pattern: "(?:^|[\\r\\n\\s])\\d+\\s+\\d+\\s+obj\\b")

    /// True if a raw PDF byte slice declares at least one indirect object (`N G obj`).
    static func containsIndirectObject(_ slice: Data.SubSequence) -> Bool {
        guard let latin1 = String(data: Data(slice), encoding: .isoLatin1) else { return true }
        let ns = latin1 as NSString
        return indirectObjectRegex.firstMatch(in: latin1, range: NSRange(location: 0, length: ns.length)) != nil
    }

    static func snapshot(_ document: PDFDocument) -> Snapshot {
        var snapshot = Snapshot()
        for (key, value) in document.documentAttributes ?? [:] {
            guard let key = key as? String else { continue }
            snapshot.properties[key] = text(value)
        }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let lines = (page.string ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            snapshot.pages.append(Array(lines.filter { !$0.isEmpty }.prefix(maxLinesPerPage)))
            for annotation in page.annotations {
                if annotation.type == "Widget", let name = annotation.fieldName {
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
        let difference = new.difference(from: old)
        var removed: [Int: String] = [:]
        var inserted: [Int: String] = [:]
        for change in difference {
            switch change {
            case .remove(let offset, let line, _): removed[offset] = line
            case .insert(let offset, let line, _): inserted[offset] = line
            }
        }
        var result: [(String?, String?)] = []
        var usedInsertions = Set<Int>()
        for offset in removed.keys.sorted() {
            // A line replaced in place has the same position in both versions, give or take earlier edits.
            let shift = inserted.keys.filter { $0 < offset }.count - removed.keys.filter { $0 < offset }.count
            if let partner = inserted[offset + shift], !usedInsertions.contains(offset + shift) {
                usedInsertions.insert(offset + shift)
                result.append((removed[offset], partner))
            } else {
                result.append((removed[offset], nil))
            }
        }
        for offset in inserted.keys.sorted() where !usedInsertions.contains(offset) {
            result.append((nil, inserted[offset]))
        }
        return result
    }
}

private extension PDFAnnotation {
    var buttonWidgetStateString: String? {
        widgetFieldType == .button ? (buttonWidgetState == .onState ? "On" : "Off") : nil
    }
}
