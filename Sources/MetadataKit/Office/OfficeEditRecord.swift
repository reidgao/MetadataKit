import Foundation

/// Who edited a workbook or presentation, by the records it keeps of that: the log of a shared workbook, which also has
/// the values cells had before, and PowerPoint's list of edits. Neither program shows them.
enum OfficeEditRecord {
    struct Editor {
        /// Nil when the record names nobody. What was changed is in it all the same.
        let name: String?
        /// When they last edited the file.
        let date: Date?
    }

    private struct Edit {
        let name: String?
        /// All in one form, so the latest is the greatest. Without a time zone it is by the clock of whoever edited.
        let time: String?
    }

    /// Everyone the records name, each once. `views` are the personal views of a shared workbook, which stay in it when
    /// sharing ends and the log goes.
    static func editors(in parts: [OfficeElement], views: [OfficeElement]) -> [Editor] {
        let edits = parts.flatMap(edits)
        var seen: Set<String> = []
        let names = edits.compactMap(\.name).filter { seen.insert($0).inserted }
        let last = Dictionary(edits.compactMap { edit in edit.name.flatMap { name in edit.time.map { (name, $0) } } }, uniquingKeysWith: max)
        let editors = Set(names)
        // Excel puts a dash and words in its own language after the person's name.
        let viewers = views.compactMap { OfficeReview.name($0.attributes["name"]) }.filter { view in
            let person = view.range(of: " - ", options: .backwards).map { String(view[..<$0.lowerBound]) }
            return person.map(editors.contains) != true && seen.insert(view).inserted
        }
        let known = names.map { Editor(name: $0, date: OfficeReview.clockDate(last[$0])) } + viewers.map { Editor(name: $0, date: nil) }
        guard known.isEmpty, parts.contains(where: isLog) else { return known }
        return [Editor(name: nil, date: OfficeReview.clockDate(edits.compactMap(\.time).max()))]
    }

    /// The views Excel made of the workbook for each person who opened it while it was shared, not those someone saved.
    static func personalViews(in workbook: OfficeElement) -> [OfficeElement] {
        (workbook.child("customWorkbookViews")?.children ?? []).filter { $0.attributes.isOn("personalView") }
    }

    /// Whether the part records edits. The list of people who have the workbook open doesn't, and is often empty.
    private static func isLog(_ part: OfficeElement) -> Bool { ["headers", "revisions", "chgInfo"].contains(part.name) }

    private static func edits(in part: OfficeElement) -> [Edit] {
        switch part.name {
        case "headers":
            part.children.filter { $0.name == "header" }.map { Edit(name: OfficeReview.name($0.attributes["userName"]), time: $0.attributes["dateTime"]) }
        case "users":
            part.children.map { Edit(name: OfficeReview.name($0.attributes["name"]), time: $0.attributes["dateTime"]) }
        case "chgInfo":
            part.all.filter { $0.name == "chgData" }.map { edit in
                let person = OfficeReview.name(edit.attributes["name"], edit.attributes["email"], edit.attributes["userId"])
                // PowerPoint gives the time in UTC without saying so.
                return Edit(name: person, time: edit.attributes["dt"].map { $0.hasSuffix("Z") ? $0 : $0 + "Z" })
            }
        default:
            []
        }
    }
}
