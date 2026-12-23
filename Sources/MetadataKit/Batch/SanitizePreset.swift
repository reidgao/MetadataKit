import Darwin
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
        hasRemovableHistory: Bool,
        preset: SanitizePreset,
        overlayTemplate: MetadataTemplate? = nil
    ) -> BatchFilePlan {
        let basePlan: BatchFilePlan
        switch preset {
        case .stripAll:
            basePlan = planRemoval(url: url, sections: sections, hasRemovableHistory: hasRemovableHistory, mode: .allMetadata(removeHistory: true))
        case .socialSafe, .legalClean, .studioDelivery:
            basePlan = planRemoval(
                url: url,
                sections: sections,
                hasRemovableHistory: hasRemovableHistory,
                mode: .categories(preset.stripCategories, removeHistory: preset.removesHistory)
            )
        }

        guard let overlayTemplate else { return basePlan }

        return planTemplate(url: url, sections: sections, hasRemovableHistory: hasRemovableHistory, template: overlayTemplate,
                            conflictOverride: nil, preset: basePlan)
    }
}

public extension MetadataFile {
    /// Suggests a non-destructive clean copy filename (e.g., `Contract.pdf` -> `Contract_clean.pdf`).
    static func defaultCleanCopyName(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        return ext.isEmpty ? "\(stem)_clean" : "\(stem)_clean.\(ext)"
    }

    /// Build and verify the copy in a private sibling directory. Publication is a single
    /// exclusive rename, so even a target created during verification is never replaced.
    /// A custom verifier decides whether any remaining read-only fields are acceptable.
    @discardableResult
    static func exportCleanCopy(
        from source: URL,
        to destination: URL,
        changes: Changes,
        exiftool: ExifTool,
        verify: (@Sendable (URL, [FieldID]) async throws -> Void)? = nil,
        beforePublish: (@Sendable () throws -> Void)? = nil
    ) async throws -> [FieldID] {
        try Task.checkCancellation()
        let original = try FileAttributes.times(source, requireRegular: true)
        guard source.pathExtension.lowercased() == destination.pathExtension.lowercased(),
              !destination.hasDirectoryPath else {
            throw MetadataError.notEditable(field: destination.lastPathComponent)
        }
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var st = stat()
        guard lstat(destination.path, &st) == -1, errno == ENOENT else {
            throw MetadataError.writeFailed(file: destination.lastPathComponent, code: EEXIST)
        }
        let work = parent.appendingPathComponent(".metadata-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(work.path, 0o700) == 0 else {
            throw MetadataError.writeFailed(file: destination.lastPathComponent, code: errno)
        }
        defer { try? fm.removeItem(at: work) }
        let staged = work.appendingPathComponent(source.lastPathComponent)
        try fm.copyItem(at: source, to: staged)
        let copied = try FileAttributes.times(staged, requireRegular: true)
        guard copied.size == original.size else { throw MetadataError.unreadable(detail: "Incomplete copy") }
        try FileAttributes.verify(source, original: original)
        let remaining = try await save(staged, changes, exiftool: exiftool)
        let ready = try FileAttributes.times(staged, requireRegular: true)
        if let verify {
            try await verify(staged, remaining)
        } else {
            if let first = remaining.first { throw MetadataError.removeFailed(attribute: first.name, code: EIO) }
            if changes.deletions.isEmpty { _ = try await load(staged, exiftool: exiftool) }
        }
        try Task.checkCancellation()
        try FileAttributes.verify(source, original: original)
        try FileAttributes.verify(staged, original: ready)
        try beforePublish?()
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw MetadataError.writeFailed(file: destination.lastPathComponent, code: errno)
        }
        return remaining
    }
}
