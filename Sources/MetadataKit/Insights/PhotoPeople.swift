import Foundation

/// Extracts people / face names appearing in photos and videos from standard embedded metadata
/// (Apple Photos exports, IPTC Extension `PersonInImage`, MWG Face Regions `RegionName`,
/// Microsoft Photo `RegionPersonDisplayName`, Lightroom / digiKam hierarchical tags,
/// macOS extended attributes, and companion `.xmp` sidecar files).
public enum PhotoPeople {
    /// Dedicated read-only section title used for companion `.xmp` sidecar metadata.
    public static let sidecarSectionTitle = "XMP Sidecar"

    /// Media extensions that may carry a companion `.xmp` sidecar file (e.g. Apple Photos
    /// "Export Unmodified Original → Export IPTC as XMP", Lightroom, or `osxphotos`).
    public static let sidecarMediaExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff", "webp", "gif", "avif", "jxl", "jp2", "psd",
        "dng", "crw", "cr2", "cr3", "nef", "nrw", "arw", "raf", "orf", "rw2", "rwl", "pef", "srw", "3fr", "fff", "x3f",
        "mp4", "mov", "m4v",
    ]

    /// Direct tag names whose values list people appearing in the photo.
    public static let directTagNames: Set<String> = [
        "PersonInImage",
        "PersonInImageName",
        "RegionName",
        "RegionPersonDisplayName",
        "ImageRegionName",
        "People",
        "Personality",
        "com.apple.metadata:kMDItemPeople",
        "com.apple.metadata:kMDItemParticipants",
    ]

    /// Hierarchical keyword tags that often encode face/people entries such as
    /// `People/Alice`, `People|Alice`, `Person/Alice`, `Faces/Alice`, or `人物/张三`.
    public static let hierarchicalTagNames: Set<String> = [
        "HierarchicalSubject",
        "TagsList",
    ]

    /// All tag names related to people or face regions in photos (used by privacy findings).
    public static let findingTagNames: Set<String> = directTagNames.union([
        "PersonInImageDescription",
        "RegionPersonEmailDigest",
        "RegionPersonLiveIdCID",
        "FaceID",
        "RegionExtensionsFaceID",
    ])

    private static let nonPersonRegionTypes: Set<String> = [
        "barcode", "focus", "object", "text",
    ]

    private static let hierarchicalPeopleRoots: Set<String> = [
        "people", "person", "persons", "face", "faces", "who",
        "人物", "人像", "人名", "人物与宠物", "人物與寵物", "ピープル", "인물", "personen", "personnes", "personas",
    ]

    /// Locates a companion `.xmp` sidecar file next to `mediaURL`, if one exists.
    /// Checks both `Photo.xmp` (Apple Photos / Lightroom style) and `Photo.HEIC.xmp` (`osxphotos` / darktable style).
    public static func sidecarURL(for mediaURL: URL) -> URL? {
        let ext = mediaURL.pathExtension.lowercased()
        guard sidecarMediaExtensions.contains(ext) else { return nil }
        let fm = FileManager.default
        let stem = mediaURL.deletingPathExtension()
        let candidates = [
            stem.appendingPathExtension("xmp"),
            stem.appendingPathExtension("XMP"),
            URL(fileURLWithPath: mediaURL.path + ".xmp"),
            URL(fileURLWithPath: mediaURL.path + ".XMP"),
        ]
        for candidate in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    /// Extracts deduplicated, display-ordered names of people appearing in the media file.
    public static func extract(from sections: [FieldSection]) -> [String] {
        var names: [String] = []
        var seen: Set<String> = []

        func appendName(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                names.append(trimmed)
            }
        }

        func splitList(_ raw: String) -> [String] {
            raw.components(separatedBy: ", ").flatMap { part in
                part.split(whereSeparator: \.isNewline).map(String.init)
            }
        }

        // Priority passes ensure explicit IPTC / face region names appear first.
        let priorityGroups: [[String]] = [
            ["PersonInImage", "PersonInImageName"],
            ["RegionName"],
            ["RegionPersonDisplayName", "ImageRegionName"],
            ["People", "Personality"],
            ["com.apple.metadata:kMDItemPeople", "com.apple.metadata:kMDItemParticipants"],
        ]

        for tagGroup in priorityGroups {
            for section in sections {
                let regionTypes: [String] = section.fields
                    .first { $0.id.name == "RegionType" && !$0.value.isEmpty }
                    .map { splitList($0.value).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } }
                    ?? []

                for field in section.fields where tagGroup.contains(field.id.name) && field.kind != .binary && !field.value.isEmpty {
                    let values = splitList(field.value)
                    if field.id.name == "RegionName", !regionTypes.isEmpty {
                        // If every tagged region is explicitly a non-person region (e.g. Focus / BarCode), skip.
                        let allNonPerson = regionTypes.allSatisfy { nonPersonRegionTypes.contains($0) }
                        if allNonPerson { continue }

                        // When types and names match 1-to-1, omit entries explicitly tagged as Focus/BarCode/etc.
                        if regionTypes.count == values.count {
                            for (value, type) in zip(values, regionTypes) where !nonPersonRegionTypes.contains(type) {
                                appendName(value)
                            }
                            continue
                        }
                    }
                    for value in values {
                        appendName(value)
                    }
                }
            }
        }

        // Hierarchical people keywords (Lightroom `People|Alice`, digiKam `People/Alice`, etc.)
        for section in sections {
            for field in section.fields where hierarchicalTagNames.contains(field.id.name) && !field.value.isEmpty {
                for entry in splitList(field.value) {
                    let parts = entry
                        .split(whereSeparator: { $0 == "/" || $0 == "|" })
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    guard parts.count >= 2,
                          let root = parts.first?.lowercased(),
                          hierarchicalPeopleRoots.contains(root),
                          let leaf = parts.last else { continue }
                    appendName(leaf)
                }
            }
        }

        return names
    }
}
