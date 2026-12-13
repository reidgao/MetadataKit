import Foundation

/// What metadata a batch removal operation should strip from each selected file.
public enum BatchRemoveMode: Equatable, Sendable {
    /// Remove every deletable metadata group and field, optionally stripping revision history & comments too.
    case allMetadata(removeHistory: Bool)
    /// Remove deletable fields matching any selected privacy category, optionally stripping revision history & comments.
    case categories(Set<Finding.Kind>, removeHistory: Bool)
    /// Remove deletable fields whose tag name matches any entry in `tagNames`.
    case specificFields(Set<String>, removeHistory: Bool)
}

/// Previewable, exact set of metadata edits, removals, and additions planned for one file.
public struct BatchFilePlan: Equatable, Sendable {
    public let url: URL
    public let changes: Changes
    public let editCount: Int
    public let removalCount: Int
    public let additionCount: Int
    public let removesHistory: Bool

    public init(
        url: URL,
        changes: Changes,
        editCount: Int,
        removalCount: Int,
        additionCount: Int,
        removesHistory: Bool
    ) {
        self.url = url
        self.changes = changes
        self.editCount = editCount
        self.removalCount = removalCount
        self.additionCount = additionCount
        self.removesHistory = removesHistory
    }

    public var isEmpty: Bool { changes.isEmpty }
    public var totalOperations: Int { editCount + removalCount + additionCount + (removesHistory ? 1 : 0) }
}

/// Pure, deterministic planner converting batch removal rules or a `MetadataTemplate` into a `Changes` payload
/// tailored to each file's actual loaded sections and format constraints.
public enum BatchPlanner {
    /// Plans a batch metadata removal for a single file based on its already-loaded sections and history.
    public static func planRemoval(
        url: URL,
        sections: [FieldSection],
        history: ChangeHistory?,
        mode: BatchRemoveMode
    ) -> BatchFilePlan {
        var deletions: Set<FieldID> = []
        var wantsHistoryRemoval = false

        switch mode {
        case .allMetadata(let removeHistory):
            wantsHistoryRemoval = removeHistory
            for section in sections {
                if section.isGroupDeletable {
                    if section.fields.contains(where: { !$0.value.isEmpty || $0.isDeletable }) {
                        deletions.insert(FieldID(group: section.title, name: "all"))
                    }
                } else {
                    for field in section.fields where field.isDeletable && !field.value.isEmpty {
                        deletions.insert(field.id)
                    }
                }
            }

        case .categories(let categories, let removeHistory):
            wantsHistoryRemoval = removeHistory
            let findings = Findings.analyze(sections)
            var matchedIDs: Set<FieldID> = []
            for finding in findings where categories.contains(finding.kind) {
                for id in finding.removable {
                    matchedIDs.insert(id)
                }
            }
            // If GPS location is targeted and the whole GPS section is group-deletable, clear the entire GPS group cleanly.
            if categories.contains(.location),
               let gpsSection = sections.first(where: { $0.title == "GPS" && $0.isGroupDeletable }),
               !gpsSection.fields.isEmpty {
                deletions.insert(FieldID(group: "GPS", name: "all"))
                let gpsIDs = Set(gpsSection.fields.map(\.id))
                matchedIDs.subtract(gpsIDs)
            }
            deletions.formUnion(matchedIDs)

        case .specificFields(let tagNames, let removeHistory):
            wantsHistoryRemoval = removeHistory
            for section in sections {
                for field in section.fields where field.isDeletable && !field.value.isEmpty && tagNames.contains(field.id.name) {
                    deletions.insert(field.id)
                }
            }
        }

        let canCleanHistory = wantsHistoryRemoval
            && HistoryCleaner.supports(url)
            && HistoryCleaner.obstacle(url) == nil
            && history?.hasRecordedChanges == true

        let changes = Changes(deletions: deletions, removeHistory: canCleanHistory)
        return BatchFilePlan(
            url: url,
            changes: changes,
            editCount: 0,
            removalCount: removalCount(deletions, fields: sections.flatMap(\.fields)),
            additionCount: 0,
            removesHistory: canCleanHistory
        )
    }

    /// Plans applying a `MetadataTemplate` to a single file, adapting semantic rules to the file's format.
    public static func planTemplate(
        url: URL,
        sections: [FieldSection],
        history: ChangeHistory?,
        template: MetadataTemplate,
        conflictOverride: TemplateConflictPolicy? = nil
    ) -> BatchFilePlan {
        planTemplate(url: url, sections: sections, history: history, template: template,
                     conflictOverride: conflictOverride, preset: nil)
    }

    static func planTemplate(
        url: URL,
        sections: [FieldSection],
        history: ChangeHistory?,
        template: MetadataTemplate,
        conflictOverride: TemplateConflictPolicy?,
        preset: BatchFilePlan?
    ) -> BatchFilePlan {
        let ext = url.pathExtension.lowercased()
        let policy = conflictOverride ?? template.conflictPolicy
        var edits: [FieldID: String] = [:]
        var deletions = preset?.changes.deletions ?? []
        var additions: [NewField] = []

        // 1. Strip requested privacy categories first.
        if !template.stripCategories.isEmpty {
            let stripPlan = planRemoval(
                url: url,
                sections: sections,
                history: history,
                mode: .categories(template.stripCategories, removeHistory: false)
            )
            deletions.formUnion(stripPlan.changes.deletions)
        }

        // 2. Apply explicit field rules (set / remove). Note: explicit sets win over category strips.
        let allFields = sections.flatMap(\.fields)

        for rule in template.rules {
            switch rule.action {
            case .remove:
                let addition = additionTagName(for: rule.target, ext: ext, sections: sections)
                additions.removeAll { $0.name == addition }
                for field in matchingFields(for: rule.target, in: allFields, ext: ext) {
                    edits.removeValue(forKey: field.id)
                    if field.isDeletable && !field.value.isEmpty { deletions.insert(field.id) }
                }

            case .set(let rawValue):
                let newValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !newValue.isEmpty else { continue }
                let existing = matchingFields(for: rule.target, in: allFields, ext: ext)

                if !existing.isEmpty {
                    for field in existing where field.isEditable {
                        let current = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if policy == .fillEmptyOnly && !current.isEmpty { continue }
                        preserve(field.id, in: &deletions, fields: allFields)
                        edits[field.id] = current == newValue ? nil : newValue
                    }
                } else if let additionTag = additionTagName(for: rule.target, ext: ext, sections: sections) {
                    guard canAddTag(additionTag, ext: ext, sections: sections) else { continue }
                    if let index = additions.firstIndex(where: { $0.name == additionTag }) {
                        if policy == .overwrite { additions[index].value = newValue }
                    } else {
                        additions.append(NewField(name: additionTag, value: newValue))
                    }
                }
            }
        }

        let canCleanHistory = (template.removeHistory || preset?.removesHistory == true)
            && HistoryCleaner.supports(url)
            && HistoryCleaner.obstacle(url) == nil
            && history?.hasRecordedChanges == true

        let changes = Changes(edits: edits, deletions: deletions, additions: additions, removeHistory: canCleanHistory)
        return BatchFilePlan(
            url: url,
            changes: changes,
            editCount: edits.count,
            removalCount: removalCount(deletions, fields: allFields),
            additionCount: additions.count,
            removesHistory: canCleanHistory
        )
    }

    /// Replace a group wipe with the actual remaining field deletions when an explicit edit wins.
    public static func preserve(_ id: FieldID, in deletions: inout Set<FieldID>, fields: [Field]) {
        if deletions.remove(FieldID(group: id.group, name: "all")) != nil {
            for field in fields where field.id.group == id.group && field.isDeletable && !field.value.isEmpty {
                deletions.insert(field.id)
            }
        }
        deletions.remove(id)
    }

    static func removalCount(_ deletions: Set<FieldID>, fields: [Field]) -> Int {
        fields.filter { field in
            !field.value.isEmpty && (deletions.contains(field.id)
                || deletions.contains(FieldID(group: field.id.group, name: "all")))
        }.count
    }

    private static func matchingFields(for target: TemplateFieldTarget, in fields: [Field], ext: String) -> [Field] {
        switch target {
        case .semantic(let semantic):
            return fields.filter { semantic.matches($0.id, pathExtension: ext) }
        case .tag(let group, let name):
            if let group, !group.isEmpty {
                return fields.filter { $0.id.group == group && $0.id.name == name }
            }
            return fields.filter { $0.id.name == name }
        }
    }

    private static func additionTagName(for target: TemplateFieldTarget, ext: String, sections: [FieldSection]) -> String? {
        switch target {
        case .semantic(let semantic):
            return semantic.preferredAdditionTag(forExtension: ext)
        case .tag(let group, let name):
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty else { return nil }
            if let group, !group.isEmpty {
                return "\(group):\(cleanName)"
            }
            return cleanName
        }
    }

    private static func canAddTag(_ tag: String, ext: String, sections: [FieldSection]) -> Bool {
        // Signed/locked PDFs have zero editable PDF/XMP fields; never attempt to append tags to them.
        if ext == "pdf" {
            let hasAnyWritable = sections.flatMap(\.fields).contains {
                ($0.id.group == "PDF" || $0.id.group.hasPrefix("XMP")) && $0.isEditable
            }
            guard hasAnyWritable else { return false }
            let parts = tag.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, let group = parts.first {
                return group == "PDF" || group.hasPrefix("XMP")
            }
            return true
        }
        return true
    }
}
