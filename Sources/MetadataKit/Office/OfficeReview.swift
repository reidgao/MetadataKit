import Foundation

/// What a workbook or presentation holds beside the sheets and slides its reader sees: comments and the people in
/// them, speaker notes, records of who edited it, and what is hidden.
struct OfficeReview {
    private static let extensions: Set<String> = [
        "xlsx", "xlsm", "xltx", "xltm", "pptx", "pptm", "potx", "potm", "ppsx", "ppsm",
    ]

    static func supports(_ url: URL) -> Bool { supports(pathExtension: url.pathExtension) }
    static func supports(pathExtension: String) -> Bool { extensions.contains(pathExtension.lowercased()) }

    /// Something someone wrote, and where.
    private struct Entry {
        let kind: Change.Kind
        var place = ""
        var text: String?
        var author: String?
        var date: Date?
    }

    private struct Person {
        let id: String
        let name: String
    }

    /// A sheet or slide, as the workbook or presentation lists it.
    struct Page {
        let item: OfficeElement
        let part: String?
        /// Slides have none.
        var name: String { item.attributes["name"] ?? "" }
    }

    let package: OfficePackage
    /// The workbook or presentation itself.
    let main: OfficeElement
    let pages: [Page]
    /// The parts that hold nothing but comments, people, notes and records.
    let parts: Set<String>
    /// The drawings with the boxes of comments, which hold the sheet's buttons as well.
    let drawings: [String: OfficeDrawing]
    let changes: [Change]

    var isWorkbook: Bool { main.name == "workbook" }
    var personalViews: [OfficeElement] { OfficeEditRecord.personalViews(in: main) }

    var history: ChangeHistory { ChangeHistory(revisions: 0, changes: changes) }

    init(contentsOf url: URL) throws { try self.init(bytes: [UInt8](Data(contentsOf: url))) }

    init(bytes: [UInt8]) throws {
        let package = try OfficePackage(ZipArchive(bytes: bytes))
        let found = try OfficeReviewPart.find(in: package)
        let main = try package.read(package.main)
        guard let list = ["workbook": (name: "sheets", item: "sheet"), "presentation": (name: "sldIdLst", item: "sldId")][main.name] else {
            throw MetadataError.unsupportedStructure(detail: "Unrecognised Office document")
        }
        let pages = (main.child(list.name)?.children ?? []).filter { $0.name == list.item }.map { item in
            Page(item: item, part: package.links[package.main]?.first { item.references.contains($0.id) }?.target)
        }
        self.package = package
        self.main = main
        self.pages = pages
        parts = Set(found.keys)
        drawings = main.name == "workbook" ? try OfficeDrawing.find(in: package) : [:]

        let placed = Self.placed(found, on: pages, in: package)
        let written = main.name == "workbook" ? Self.sheetEntries(placed) : Self.slideEntries(placed)
        let boxes = Self.placed(drawings.compactMapValues(\.root), on: pages, in: package)
        let entries = written + Self.boxEntries(boxes, beside: written)
        let elements = found.sorted { $0.key < $1.key }.map(\.value)
        let people = elements.flatMap(Self.people).map(\.name)
        let records = OfficeEditRecord.editors(in: elements, views: OfficeEditRecord.personalViews(in: main)).map {
            Entry(kind: .editRecord, author: $0.name, date: $0.date)
        }
        changes = (entries + Self.unmentioned(people, in: entries) + records).enumerated().map { index, entry in
            Change(id: index, kind: entry.kind, revision: nil, place: entry.place, before: nil,
                   after: ChangeHistory.excerpt(entry.text), author: entry.author, date: entry.date)
        }
    }

    // MARK: What can't be told

    /// How many files inside each other are opened. No one nests them deeper by hand.
    private static let maxNesting = 3
    /// A file made to keep the reader busy can hold any number of them.
    private static let maxFiles = 500

    /// Whether there is more than `changes` and `hidden()` say, or may be: a drawing that can't be read, or a file embedded
    /// in this one, such as the workbook behind a chart, that holds such things as well. Cleaning leaves those alone.
    func hasDoubtfulParts(nesting: Int = 1) throws -> Bool {
        let files = package.embeddedFiles
        guard files.count <= Self.maxFiles, drawings.values.allSatisfy({ $0.root != nil }) else { return true }
        return try files.contains { part in
            try Task.checkCancellation()
            guard nesting < Self.maxNesting, let inner = try? OfficeReview(bytes: package.bytes(part)) else { return true }
            return try !inner.changes.isEmpty || !inner.hidden().isEmpty || inner.hasDoubtfulParts(nesting: nesting + 1)
        }
    }

    /// The comment parts in the order of the sheets or slides they are on, those nothing leads to last. A sheet goes by
    /// its name, a slide by its number.
    private static func placed(_ parts: [String: OfficeElement], on pages: [Page], in package: OfficePackage) -> [(element: OfficeElement, page: String)] {
        let labelled = pages.enumerated().map { index, page in (part: page.part, label: page.item.attributes["name"] ?? "\(index + 1)") }
        var rest = parts
        var placed: [(OfficeElement, String)] = []
        for page in labelled {
            for case let target? in (page.part.flatMap { package.links[$0] } ?? []).map(\.target) {
                if let element = rest.removeValue(forKey: target) { placed.append((element, page.label)) }
            }
        }
        // A notes page names its own slide.
        let orphans = rest.sorted { $0.key < $1.key }.map { name, element in
            let targets = Set((package.links[name] ?? []).compactMap(\.target))
            return (element, labelled.first { page in page.part.map(targets.contains) == true }?.label ?? "")
        }
        return placed + orphans
    }

    // MARK: Workbooks

    private static func sheetEntries(_ parts: [(element: OfficeElement, page: String)]) -> [Entry] {
        let threads = parts.map(\.element).filter { $0.name == "ThreadedComments" }.flatMap(\.children)
        // For versions that don't know threads, Excel repeats each one as a comment whose author is the thread's ID.
        let repeats = Set(threads.compactMap { $0.attributes["id"].map { threadMark + $0 } })
        let people = names(parts.map(\.element).filter { $0.name == "personList" })
        return parts.flatMap { element, sheet -> [Entry] in
            func entry(_ comment: OfficeElement, author: String?, date: Date?) -> Entry {
                Entry(kind: .comment, place: place(sheet, comment.attributes["ref"] ?? ""), text: text(of: comment), author: author, date: date)
            }
            switch element.name {
            case "comments":
                let writers = element.child("authors")?.children.map(\.text) ?? []
                let own = names([element])
                return (element.child("commentList")?.children ?? []).compactMap { comment in
                    let id = comment.attributes["authorId"] ?? ""
                    if let index = Int(id), writers.indices.contains(index), repeats.contains(writers[index]) { return nil }
                    return entry(comment, author: own[id], date: nil)
                }
            case "ThreadedComments":
                return element.children.map {
                    entry($0, author: people[$0.attributes["personId"] ?? ""], date: universalDate($0.attributes["dT"]))
                }
            default:
                return []
            }
        }
    }

    /// The boxes whose comment is gone. Excel draws one for every comment, and those are listed already. Without a link to
    /// the sheet, a comment or a box tells only the cell, so that has to do.
    private static func boxEntries(_ drawings: [(element: OfficeElement, page: String)], beside comments: [Entry]) -> [Entry] {
        let places = Set(comments.map(\.place))
        let cells = Set(places.compactMap { $0.split(separator: "!").last.map(String.init) })
        func isListed(_ cell: String, on sheet: String) -> Bool {
            sheet.isEmpty ? cells.contains(cell) : places.contains(place(sheet, cell)) || places.contains(cell)
        }
        return drawings.flatMap { drawing, sheet in
            OfficeDrawing.boxes(in: drawing).filter { !isListed($0.cell, on: sheet) }.map {
                Entry(kind: .comment, place: place(sheet, $0.cell), text: $0.text)
            }
        }
    }

    private static func place(_ sheet: String, _ cell: String) -> String { [sheet, cell].filter { !$0.isEmpty }.joined(separator: "!") }

    // MARK: Presentations

    private static func slideEntries(_ parts: [(element: OfficeElement, page: String)]) -> [Entry] {
        let people = names(parts.map(\.element).filter { $0.name.hasSuffix("uthorLst") })
        return parts.flatMap { element, slide -> [Entry] in
            switch element.name {
            case "cmLst":
                return element.children.flatMap { [$0] + ($0.child("replyLst")?.children ?? []) }.map { comment in
                    let date = comment.attributes["created"].map(universalDate) ?? clockDate(comment.attributes["dt"])
                    return Entry(kind: .slideComment, place: slide, text: text(of: comment),
                                 author: people[comment.attributes["authorId"] ?? ""], date: date)
                }
            case "notes":
                return notes(element).map { [Entry(kind: .speakerNotes, place: slide, text: $0.isEmpty ? nil : $0)] } ?? []
            default:
                return []
            }
        }
    }

    /// What was written on a notes page, without what PowerPoint puts on every one: the slide's picture and number
    /// and the date. Nil when there is nothing; empty when there are only pictures or objects.
    private static func notes(_ page: OfficeElement) -> String? {
        let own = shapes(page).filter { !["sldImg", "sldNum", "dt"].contains(placeholder($0)) }
        let text = own.flatMap(lines).joined(separator: "\n")
        let hasObjects = own.flatMap(\.all).contains { ["pic", "graphicFrame", "contentPart"].contains($0.name) || !$0.references.isEmpty }
        return text.isEmpty && !hasObjects ? nil : text
    }

    static func shapes(_ page: OfficeElement) -> [OfficeElement] { page.child("cSld")?.child("spTree")?.children ?? [] }

    static func placeholder(_ shape: OfficeElement) -> String? {
        shape.child("nvSpPr")?.child("nvPr")?.child("ph")?.attributes["type"]
    }

    static func lines(_ shape: OfficeElement) -> [String] {
        shape.paragraphs.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // MARK: Text and people

    private static let threadMark = "tc="

    private static func text(of comment: OfficeElement) -> String {
        if let body = comment.child("txBody") { return body.paragraphs.joined(separator: "\n") }
        guard let text = comment.child("text") else { return comment.runs }
        return text.children.isEmpty ? text.text : text.runs
    }

    /// The first of these ways to name someone that says anything.
    static func name(_ names: String?...) -> String? {
        names.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    /// Everyone a part names, with the ID its comments use for them.
    private static func people(in element: OfficeElement) -> [Person] {
        func person(_ id: String?, _ name: String?) -> Person? { name.map { Person(id: id ?? "", name: $0) } }
        switch element.name {
        case "comments":
            return (element.child("authors")?.children ?? []).enumerated().compactMap { index, author in
                author.text.hasPrefix(threadMark) ? nil : person("\(index)", name(author.text))
            }
        case "personList":
            return element.children.compactMap { person($0.attributes["id"], name($0.attributes["displayName"], $0.attributes["userId"])) }
        case "cmAuthorLst", "authorLst":
            return element.children.compactMap {
                person($0.attributes["id"], name($0.attributes["name"], $0.attributes["initials"], $0.attributes["userId"]))
            }
        case "Tasks":
            return element.all.compactMap { person($0.attributes["userId"], name($0.attributes["userName"])) }
        default:
            return []
        }
    }

    private static func names(_ lists: [OfficeElement]) -> [String: String] {
        Dictionary(lists.flatMap(people).map { ($0.id, $0.name) }) { first, _ in first }
    }

    /// Names stay in the file after the last comment by that person is deleted.
    private static func unmentioned(_ people: [String], in entries: [Entry]) -> [Entry] {
        var seen = Set(entries.compactMap(\.author))
        return people.filter { seen.insert($0).inserted }.map { Entry(kind: .commentAuthor, text: $0) }
    }

    // MARK: Dates

    /// Threads and modern comments give the time in UTC, sometimes without saying so.
    private static func universalDate(_ text: String?) -> Date? {
        let seconds = withoutFraction(text)
        return WordHistory.date(seconds) ?? WordHistory.date(seconds.map { $0 + "Z" })
    }

    /// Classic comments and the log of a shared workbook give the time on the author's clock, without a time zone.
    static func clockDate(_ text: String?) -> Date? {
        let seconds = withoutFraction(text)
        return WordHistory.date(seconds) ?? seconds.flatMap { DateText.parse($0.replacingOccurrences(of: "T", with: " ")) }
    }

    private static func withoutFraction(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)
    }
}
