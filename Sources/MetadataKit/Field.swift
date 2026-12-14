import Foundation

public struct FieldID: Hashable, Codable, Sendable {
    public let group: String
    public let name: String
    /// 0 for the tag itself, 1… for further copies ExifTool found elsewhere in the file.
    public let copy: Int

    public init(group: String, name: String, copy: Int = 0) {
        self.group = group
        self.name = name
        self.copy = copy
    }
}

public enum FieldKind: String, Codable, Sendable {
    case text, date, binary

    private static let datePattern = try? NSRegularExpression(
        pattern: "^\\d{4}[-:]\\d{2}[-:]\\d{2}(?:[ T]\\d{2}:\\d{2}(?::\\d{2}(?:\\.\\d+)?)?)?(?:Z|[+-]\\d{2}:?\\d{2})?$")

    static func infer(name: String, value: String) -> FieldKind {
        if value.hasPrefix("(Binary data") { return .binary }
        if value.isEmpty { return name.hasSuffix("Date") ? .date : .text }
        let ns = value as NSString
        return datePattern?.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) != nil ? .date : .text
    }
}

public struct Field: Identifiable, Hashable, Codable, Sendable {
    public let id: FieldID
    public var value: String
    public var isEditable: Bool
    public var isDeletable: Bool
    public var kind: FieldKind
    public var label: String

    public init(id: FieldID, value: String, isEditable: Bool, isDeletable: Bool, kind: FieldKind? = nil, label: String? = nil) {
        self.id = id
        self.value = value
        self.isEditable = isEditable
        self.isDeletable = isDeletable
        self.kind = kind ?? FieldKind.infer(name: id.name, value: value)
        self.label = label ?? id.name
    }
}

public struct FieldSection: Identifiable, Hashable, Codable, Sendable {
    public var title: String
    public var fields: [Field]
    /// True when the whole group can be removed in one go.
    public var isGroupDeletable: Bool
    public var id: String { title }

    public init(title: String, fields: [Field], isGroupDeletable: Bool = false) {
        self.title = title
        self.fields = fields
        self.isGroupDeletable = isGroupDeletable
    }
}

public struct NewField: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct Changes: Equatable, Sendable {
    public var edits: [FieldID: String]
    public var deletions: Set<FieldID>
    public var additions: [NewField]
    /// Also remove what the file records about earlier versions (see `HistoryCleaner`).
    public var removeHistory: Bool

    public init(edits: [FieldID: String] = [:], deletions: Set<FieldID> = [], additions: [NewField] = [], removeHistory: Bool = false) {
        self.edits = edits
        self.deletions = deletions
        self.additions = additions
        self.removeHistory = removeHistory
    }

    var hasFieldChanges: Bool { !edits.isEmpty || !deletions.isEmpty || !additions.isEmpty }
    /// Deletes fields, or clears them by setting an empty value.
    var removesValues: Bool { !deletions.isEmpty || edits.values.contains(where: \.isEmpty) }
    public var isEmpty: Bool { !hasFieldChanges && !removeHistory }

    /// Splits off the changes whose group satisfies `belongs`.
    func partitioned(_ belongs: (String) -> Bool) -> (matching: Changes, rest: Changes) {
        (
            Changes(edits: edits.filter { belongs($0.key.group) }, deletions: deletions.filter { belongs($0.group) }),
            Changes(edits: edits.filter { !belongs($0.key.group) }, deletions: deletions.filter { !belongs($0.group) }, additions: additions,
                    removeHistory: removeHistory)
        )
    }
}
