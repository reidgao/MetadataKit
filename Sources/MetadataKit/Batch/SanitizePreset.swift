import Foundation

/// Curated one-click sanitization scenarios so users choose an outcome instead of hand-picking tags.
public enum SanitizePreset: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Safe for sharing photos/media publicly: removes GPS, camera serials, software, origin,
    /// embedded preview thumbnails, and unique IDs while preserving ICC color profiles and orientation.
    case socialSafe
    /// Safe for sending contracts, proposals, and bids externally: removes author/company/software/origin,
    /// edit history tags, and permanently scrubs PDF incremental versions & Word tracked changes/comments.
    case legalClean
    /// Photographer & studio delivery: removes GPS, device serials, origin, previews, and IDs,
    /// ready to overlay a reusable Studio Copyright template.
    case studioDelivery
    /// Removes every writable metadata group/field plus recoverable document revision history.
    case stripAll

    public var id: String { rawValue }

    /// The privacy categories stripped by this preset (for `.stripAll`, all deletable metadata is removed).
    public var stripCategories: Set<Finding.Kind> {
        switch self {
        case .socialSafe:
            [.location, .device, .software, .origin, .preview, .identifiers]
        case .legalClean:
            [.people, .software, .origin, .history, .identifiers]
        case .studioDelivery:
            [.location, .device, .origin, .preview, .identifiers]
        case .stripAll:
            Set(Finding.Kind.allCases)
        }
    }

    public var removesHistory: Bool {
        switch self {
        case .legalClean, .stripAll: true
        case .socialSafe, .studioDelivery: false
        }
    }
}

public extension BatchPlanner {
    /// Plans a one-click `SanitizePreset` for a single file, optionally overlaying a `MetadataTemplate`
    /// (e.g., Studio Copyright rules on top of `.studioDelivery`).
    static func planPreset(
        url: URL,
        sections: [FieldSection],
        history: ChangeHistory?,
        preset: SanitizePreset,
        overlayTemplate: MetadataTemplate? = nil
    ) -> BatchFilePlan {
        let basePlan: BatchFilePlan
        switch preset {
        case .stripAll:
            basePlan = planRemoval(url: url, sections: sections, history: history, mode: .allMetadata(removeHistory: true))
        case .socialSafe, .legalClean, .studioDelivery:
            basePlan = planRemoval(
                url: url,
                sections: sections,
                history: history,
                mode: .categories(preset.stripCategories, removeHistory: preset.removesHistory)
            )
        }

        guard let overlayTemplate else { return basePlan }

        let templatePlan = planTemplate(
            url: url,
            sections: sections,
            history: history,
            template: overlayTemplate
        )

        var edits = basePlan.changes.edits
        var deletions = basePlan.changes.deletions
        var additions = basePlan.changes.additions

        // Explicit template edits override preset deletions for those specific fields.
        for (id, value) in templatePlan.changes.edits {
            deletions.remove(id)
            edits[id] = value
        }
        deletions.formUnion(templatePlan.changes.deletions)
        for add in templatePlan.changes.additions where !additions.contains(add) {
            additions.append(add)
        }

        let removesHistory = basePlan.removesHistory || templatePlan.removesHistory
        let merged = Changes(
            edits: edits,
            deletions: deletions,
            additions: additions,
            removeHistory: removesHistory
        )
        return BatchFilePlan(
            url: url,
            changes: merged,
            editCount: edits.count,
            removalCount: max(basePlan.removalCount, deletions.count),
            additionCount: additions.count,
            removesHistory: removesHistory
        )
    }
}

public extension MetadataFile {
    /// Suggests a non-destructive clean copy filename (e.g., `Contract.pdf` -> `Contract_clean.pdf`).
    static func defaultCleanCopyName(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        return ext.isEmpty ? "\(stem)_clean" : "\(stem)_clean.\(ext)"
    }

    /// Creates a non-destructive copy of `source` at `destination` and applies `changes` to the copy,
    /// leaving `source` completely untouched. Returns any removed fields that remained read-only.
    @discardableResult
    static func exportCleanCopy(
        from source: URL,
        to destination: URL,
        changes: Changes,
        exiftool: ExifTool
    ) async throws -> [FieldID] {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
        guard !changes.isEmpty else { return [] }
        return try await save(destination, changes, exiftool: exiftool)
    }
}
