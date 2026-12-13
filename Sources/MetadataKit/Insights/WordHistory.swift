import Foundation

/// Tracked changes and comments in a Word document: who inserted, deleted or replaced which text, when,
/// and what they commented on.
enum WordHistory {
    static func read(_ url: URL) -> ChangeHistory? {
        guard let bytes = try? [UInt8](Data(contentsOf: url)), let zip = try? ZipArchive(bytes: bytes),
              let inspection = try? WordCleaner.inspect(zip), let document = try? zip.read(inspection.main) else { return nil }
        let body = DocumentReader.parse(Data(document))
        let comments = (try? zip.read(inspection.comments)).flatMap { $0 }.map { CommentReader.parse(Data($0)) } ?? [:]
        var changes: [Change] = []
        func add(_ kind: Change.Kind, place: String, before: String?, after: String?, author: String?, date: Date?) {
            changes.append(Change(id: changes.count, kind: kind, revision: nil, place: ChangeHistory.excerpt(place, limit: 160) ?? "",
                                  before: ChangeHistory.excerpt(before), after: ChangeHistory.excerpt(after), author: author, date: date))
        }
        for paragraph in body.paragraphs {
            var index = 0
            let runs = paragraph.runs
            while index < runs.count {
                let run = runs[index]
                guard let mark = run.mark else { index += 1; continue }
                // A deletion followed by an insertion by the same person at the same time is a replacement.
                if mark.kind == .deletion, index + 1 < runs.count, let next = runs[index + 1].mark, next.kind == .insertion,
                   next.author == mark.author {
                    add(.replacement, place: paragraph.original, before: run.text, after: runs[index + 1].text,
                        author: mark.author, date: mark.date)
                    index += 2
                    continue
                }
                add(mark.kind == .deletion ? .deletion : .insertion, place: paragraph.original,
                    before: mark.kind == .deletion ? run.text : nil, after: mark.kind == .insertion ? run.text : nil,
                    author: mark.author, date: mark.date)
                index += 1
            }
        }
        for id in body.commentOrder {
            guard let comment = comments[id] else { continue }
            add(.comment, place: body.commentAnchors[id] ?? "", before: nil, after: comment.text, author: comment.author, date: comment.date)
        }
        return ChangeHistory(revisions: 0, changes: changes, totalChangeCount: inspection.recordedCount)
    }

    static func date(_ text: String?) -> Date? {
        text.flatMap { ISO8601DateFormatter().date(from: $0) }
    }
}

/// Text runs of each paragraph, marked when they are a tracked insertion or deletion, and the text each
/// comment is attached to.
private final class DocumentReader: NSObject, XMLParserDelegate {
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
        /// The paragraph as it read before the tracked changes.
        var original: String { runs.filter { $0.mark?.kind != .insertion }.map(\.text).joined() }
    }

    private(set) var paragraphs: [Paragraph] = []
    private(set) var commentAnchors: [String: String] = [:]
    private(set) var commentOrder: [String] = []
    private var current = Paragraph()
    private var mark: Mark?
    private var inText = false
    private var openComments: [String] = []

    static func parse(_ data: Data) -> DocumentReader {
        let reader = DocumentReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        switch element {
        case "w:p": current = Paragraph()
        case "w:ins", "w:del":
            mark = Mark(kind: element == "w:ins" ? .insertion : .deletion, author: attributes["w:author"],
                        date: WordHistory.date(attributes["w:date"]))
        case "w:t", "w:delText":
            inText = true
            if let last = current.runs.last, last.mark?.kind == mark?.kind, last.mark?.author == mark?.author,
               last.mark?.date == mark?.date {
                return
            }
            current.runs.append(Run(text: "", mark: mark))
        case "w:commentRangeStart":
            if let id = attributes["w:id"] {
                openComments.append(id)
                commentOrder.append(id)
                commentAnchors[id] = ""
            }
        case "w:commentRangeEnd":
            if let id = attributes["w:id"] { openComments.removeAll { $0 == id } }
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        switch element {
        case "w:p": paragraphs.append(current)
        case "w:ins", "w:del": mark = nil
        case "w:t", "w:delText": inText = false
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inText, !current.runs.isEmpty else { return }
        current.runs[current.runs.count - 1].text += string
        for id in openComments { commentAnchors[id, default: ""] += string }
    }
}

/// Each comment's author, date and text, by ID.
private final class CommentReader: NSObject, XMLParserDelegate {
    struct Comment {
        let author: String?
        let date: Date?
        var text = ""
    }

    private var comments: [String: Comment] = [:]
    private var currentID: String?
    private var inText = false

    static func parse(_ data: Data) -> [String: Comment] {
        let reader = CommentReader()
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
