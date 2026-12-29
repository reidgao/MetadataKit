import Foundation

/// Exact changes and details, written as fields so readings can cite them like any other fact.
public struct Evidence: Sendable {
    public var changes: [Field] = []
    public var details: [Field] = []

    static let changeGroup = "Change"
    static let revisionsGroup = "Revisions"
    /// Groups whose values are already statements ("“1,000” changed to “10,000”"): a sentence that repeats one
    /// says what happened, unlike one that repeats a plain value.
    static let statementGroups: Set<String> = [changeGroup, revisionsGroup]

    public init() {}

    public init(history: ChangeHistory?, details: [Detail]) {
        changes = (history?.changes ?? []).sorted { ($0.importance, $0.id) < ($1.importance, $1.id) }.map(Self.field)
        if let history, history.earlierVersionsRecoverable {
            changes.insert(Self.fact(Self.revisionsGroup, "EarlierVersions",
                                     "\(history.revisions) versions are saved in this file; each earlier one can still be opened", label: "Saved versions"),
                           at: 0)
        }
        self.details = details.map(Self.field)
    }

    private static func fact(_ group: String, _ name: String, _ value: String, label: String) -> Field {
        Field(id: FieldID(group: group, name: name), value: value, isEditable: false, isDeletable: false, kind: .text, label: label)
    }

    private static func field(_ change: Change) -> Field {
        let quoted = { (text: String?) in text.map { "“\($0)”" } ?? "nothing" }
        var parts = [change.kind == .editRecord ? "last recorded edit"
                     : change.before == nil ? "added \(quoted(change.after))"
                     : change.after == nil ? "removed \(quoted(change.before))"
                     : "\(quoted(change.before)) changed to \(quoted(change.after))"]
        if let author = change.author { parts.append("by \(author)") }
        if let date = change.date { parts.append("on \(ISO8601DateFormatter().string(from: date))") }
        let label: String = switch change.kind {
        case .property: "\(change.place) (property)"
        case .text: "Page \(change.place) text"
        case .formField: "Form field \(change.place)"
        case .annotation: "Comment on page \(change.place)"
        case .pageCount: "Number of pages"
        case .insertion, .deletion, .replacement: "Tracked change in “\(change.place)”"
        case .comment: change.place.isEmpty ? "Comment" : "Comment on “\(change.place)”"
        case .slideComment: change.place.isEmpty ? "Comment on a slide" : "Comment on slide \(change.place)"
        case .speakerNotes: change.place.isEmpty ? "Speaker notes" : "Speaker notes for slide \(change.place)"
        case .commentAuthor: "Name kept in the list of comment authors"
        case .editRecord: "Edit record"
        }
        let revision = change.revision.map { "Revision \($0): " } ?? ""
        return fact(changeGroup, "\(change.kind.rawValue)\(change.id)", revision + parts.joined(separator: " "), label: label)
    }

    private static func field(_ detail: Detail) -> Field {
        let value: String = switch detail.kind {
        case .email: "e-mail address \(detail.reveals)"
        case .phone: "phone number \(detail.reveals)"
        case .web: "web address on \(detail.reveals): \(detail.match)"
        case .account: "the path \(detail.match) names the computer account \(detail.reveals)"
        case .server: "the path \(detail.match) names the server \(detail.reveals)"
        case .location: "the position is precise to about \(detail.reveals) metres"
        case .system: "made on \(detail.reveals)"
        case .editor: "written by \(detail.reveals), last saved by \(detail.match)"
        }
        return fact("Detail", "\(detail.kind.rawValue)|\(detail.field.id.name)", value, label: "\(detail.field.label) reveals")
    }
}
