import Foundation

/// Cross-format semantic metadata fields that map cleanly to the right tag group for photos, PDFs, Office, audio, and video.
public enum SemanticField: String, CaseIterable, Codable, Hashable, Sendable {
    case title
    case author
    case copyright
    case description
    case keywords
    case company
    case software
    case city
    case country
    case rating

    /// Candidate tag names in existing loaded sections that correspond to this semantic field.
    public var matchingTagNames: [String] {
        switch self {
        case .title: ["Title", "ObjectName"]
        case .author: ["Creator", "Author", "Artist", "By-line"]
        case .copyright: ["Rights", "Copyright", "CopyrightNotice"]
        case .description: ["Description", "Caption-Abstract", "Comments", "Subject"]
        case .keywords: ["Keywords", "Subject"]
        case .company: ["Company"]
        case .software: ["Software", "CreatorTool", "Application", "Producer"]
        case .city: ["City"]
        case .country: ["Country", "Country-PrimaryLocationName"]
        case .rating: ["Rating"]
        }
    }

    /// Preferred tag to add when a file does not yet carry any existing matching field.
    public func preferredAdditionTag(forExtension ext: String) -> String? {
        let lower = ext.lowercased()
        if OfficeKind(pathExtension: lower) != nil {
            switch self {
            case .title: return "Title"
            case .author: return "Author"
            case .description: return "Comments"
            case .keywords: return "Keywords"
            case .company: return "Company"
            case .software: return "Application"
            case .copyright, .city, .country, .rating: return nil
            }
        }
        if lower == "pdf" {
            switch self {
            case .title: return "PDF:Title"
            case .author: return "PDF:Author"
            case .copyright: return "XMP-dc:Rights"
            case .description: return "PDF:Subject"
            case .keywords: return "PDF:Keywords"
            case .software: return "PDF:Creator"
            case .company, .city, .country, .rating: return nil
            }
        }
        // Photos, audio, video, and other ExifTool-backed formats.
        switch self {
        case .title: return "XMP-dc:Title"
        case .author: return "XMP-dc:Creator"
        case .copyright: return "XMP-dc:Rights"
        case .description: return "XMP-dc:Description"
        case .keywords: return "XMP-dc:Subject"
        case .company: return "XMP-photoshop:Credit"
        case .software: return "XMP-xmp:CreatorTool"
        case .city: return "XMP-photoshop:City"
        case .country: return "XMP-photoshop:Country"
        case .rating: return "XMP-xmp:Rating"
        }
    }

    /// Returns whether a field in `sections` is a true semantic match (avoiding cross-purpose collisions like PDF:Creator = app).
    public func matches(_ id: FieldID, pathExtension ext: String) -> Bool {
        let lower = ext.lowercased()
        if lower == "pdf" {
            if self == .author && id.group == "PDF" && id.name == "Creator" { return false }
            if self == .software && id.group == "PDF" && id.name == "Creator" { return true }
            if self == .keywords && id.name == "Subject" { return false }
            if self == .description && id.group == "PDF" && id.name == "Subject" { return true }
        } else if OfficeKind(pathExtension: lower) != nil {
            if self == .keywords && id.name == "Subject" { return false }
            if self == .description && id.name == "Subject" { return false }
        } else {
            // In XMP-dc, Subject stores keywords/tags, while Description stores caption/description.
            if self == .description && id.group == "XMP-dc" && id.name == "Subject" { return false }
        }
        return matchingTagNames.contains(id.name)
    }
}

/// Identifies either a cross-format semantic field or an explicit tag name (optionally scoped to a group).
public enum TemplateFieldTarget: Hashable, Codable, Sendable {
    case semantic(SemanticField)
    case tag(group: String?, name: String)

    public var displayKey: String {
        switch self {
        case .semantic(let field): field.rawValue
        case .tag(let group, let name):
            if let group, !group.isEmpty { "\(group):\(name)" } else { name }
        }
    }
}

/// Controls whether template set-rules overwrite existing values or only populate empty fields.
public enum TemplateConflictPolicy: String, CaseIterable, Codable, Hashable, Sendable {
    case overwrite
    case fillEmptyOnly
}

/// One field-level rule inside a metadata template.
public struct TemplateRule: Identifiable, Hashable, Codable, Sendable {
    public enum Action: Hashable, Codable, Sendable {
        case set(String)
        case remove
    }

    public var id: UUID
    public var target: TemplateFieldTarget
    public var action: Action

    public init(id: UUID = UUID(), target: TemplateFieldTarget, action: Action) {
        self.id = id
        self.target = target
        self.action = action
    }
}

/// A reusable metadata preset that sets fields, removes fields/privacy categories, and optionally strips revision history.
public struct MetadataTemplate: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var rules: [TemplateRule]
    public var stripCategories: Set<Finding.Kind>
    public var removeHistory: Bool
    public var conflictPolicy: TemplateConflictPolicy
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        rules: [TemplateRule] = [],
        stripCategories: Set<Finding.Kind> = [],
        removeHistory: Bool = false,
        conflictPolicy: TemplateConflictPolicy = .overwrite,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rules = rules
        self.stripCategories = stripCategories
        self.removeHistory = removeHistory
        self.conflictPolicy = conflictPolicy
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        rules.isEmpty && stripCategories.isEmpty && !removeHistory
    }

    /// Extracts reusable populated editable fields from a loaded document into a draft template.
    public static func extract(from sections: [FieldSection], pathExtension ext: String, name: String) -> MetadataTemplate {
        let all = sections.flatMap(\.fields).filter {
            $0.isEditable && $0.kind != .binary && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var rules: [TemplateRule] = []
        var claimed: Set<FieldID> = []

        for semantic in SemanticField.allCases {
            if let hit = all.first(where: { semantic.matches($0.id, pathExtension: ext) }) {
                rules.append(TemplateRule(target: .semantic(semantic), action: .set(hit.value)))
                claimed.insert(hit.id)
            }
        }

        // Preserve any extra populated editable identity/document tags that aren't covered semantically.
        let extraInteresting = ["Artist", "Credit", "Source", "Headline", "Category", "Producer", "Subject", "Language"]
        for field in all where !claimed.contains(field.id) && extraInteresting.contains(field.id.name) {
            rules.append(TemplateRule(target: .tag(group: field.id.group, name: field.id.name), action: .set(field.value)))
        }

        return MetadataTemplate(name: name, rules: rules, stripCategories: [], removeHistory: false, conflictPolicy: .overwrite)
    }
}
