import Foundation

/// A user chooses a particular recorded value, either in the same file or in a different one.
/// A selection only authorizes writes to known counterparts in the destination.
public enum MetadataReconciliation {
    public enum Key: String, CaseIterable, Sendable {
        case title, author, copyright, description, keywords, captureDate
    }

    public struct Group: Identifiable, Hashable, Sendable {
        public let id: Key
        public let fields: [Field]
        public var hasConflict: Bool { Set(fields.map { trimmed($0.value) }).count > 1 }
    }

    /// Includes read-only sources. Empty placeholders are destinations only.
    public static func groups(in sections: [FieldSection], pathExtension: String) -> [Group] {
        let ext = pathExtension.lowercased()
        let fields = sections.flatMap(\.fields)
        var byKey: [Key: [Field]] = [:]
        for var field in fields where field.kind != .binary {
            guard let key = key(for: field.id, ext: ext), !trimmed(field.value).isEmpty else { continue }
            if key == .captureDate {
                guard let date = Capture(field, fields: fields) else { continue }
                field.value = date.full
            }
            byKey[key, default: []].append(field)
        }
        return Key.allCases.compactMap { key in byKey[key].map { Group(id: key, fields: $0) } }
    }

    public static func plan(
        selections: [Key: FieldID], from source: [FieldSection], sourceExtension: String,
        to target: [FieldSection], targetExtension: String
    ) -> Changes {
        var changes = Changes()
        guard !selections.isEmpty else { return changes }
        let origins = source.flatMap(\.fields)
        let sourceExt = sourceExtension.lowercased()
        let ext = targetExtension.lowercased()
        let fields = target.flatMap(\.fields)
        for choice in Key.allCases {
            guard let id = selections[choice], key(for: id, ext: sourceExt) == choice else { continue }
            let sources = origins.filter { $0.id == id }
            guard sources.count == 1, let chosen = sources.first, chosen.kind != .binary,
                  !trimmed(chosen.value).isEmpty else { continue }
            let matches = fields.filter { key(for: $0.id, ext: ext) == choice && $0.id.group != PhotoPeople.sidecarSectionTitle }
            if choice == .captureDate {
                guard let date = Capture(chosen, fields: origins) else { continue }
                date.apply(to: matches, fields: fields, ext: ext, changes: &changes)
                continue
            }
            for field in matches where writable(field, in: fields) && trimmed(field.value) != trimmed(chosen.value) {
                changes.edits[field.id] = chosen.value
            }
            // Office, PDF Info and common image formats already expose writable empty fields.
            // PDF copyright is the exception: it belongs in XMP, and signed PDFs have no writable Info.
            if choice == .copyright, ext == "pdf", matches.isEmpty,
               fields.contains(where: { $0.id.group == "PDF" && $0.isEditable }),
               !fields.contains(where: { $0.id.group == "XMP-dc" && $0.id.name.hasPrefix("Rights-") }) {
                changes.additions.append(NewField(name: "XMP-dc:Rights", value: chosen.value))
            }
        }
        return changes
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // ExifTool writes by group and name, not copy number. An unqualified XMP lang-alt
    // write can also remove other translations. Never target either ambiguous case.
    private static func writable(_ field: Field, in fields: [Field]) -> Bool {
        let id = field.id
        guard field.isEditable, field.kind != .binary, id.copy == 0, id.group != PhotoPeople.sidecarSectionTitle else { return false }
        let family = fields.filter { $0.id.group == id.group }
        return family.filter { $0.id.name == id.name }.count == 1 &&
            !(id.group == "XMP-dc" && family.contains { $0.id.name.hasPrefix(id.name + "-") })
    }

    private static func key(for id: FieldID, ext: String) -> Key? {
        if OfficeKind(pathExtension: ext) != nil {
            guard id.group == OfficeSection.summary else { return nil }
            switch id.name {
            case "Title": return .title
            case "Author": return .author
            case "Comments": return .description
            case "Keywords": return .keywords
            default: return nil
            }
        }
        let media = PhotoPeople.sidecarMediaExtensions.contains(ext)
        guard media || ext == "pdf" || ext == "xmp" else { return nil }
        if id.group == "XMP-dc" || (media && id.group == PhotoPeople.sidecarSectionTitle) {
            switch id.name {
            case "Title": return .title
            case "Creator": return .author
            case "Rights": return .copyright
            case "Description": return .description
            case "Subject": return .keywords
            case "DateTimeOriginal" where id.group == PhotoPeople.sidecarSectionTitle: return .captureDate
            default: return nil
            }
        }
        if ext == "pdf" {
            guard id.group == "PDF" else { return nil }
            switch id.name {
            case "Title": return .title
            case "Author": return .author
            case "Subject": return .description
            case "Keywords": return .keywords
            default: return nil
            }
        }
        if id.group == "XMP-exif" && id.name == "DateTimeOriginal" { return .captureDate }
        if id.group == "XMP-photoshop" && id.name == "DateCreated" { return .captureDate }
        guard media else { return nil }
        switch (id.group, id.name) {
        case ("IPTC", "ObjectName"): return .title
        case ("IPTC", "By-line"), ("IFD0", "Artist"): return .author
        case ("IPTC", "CopyrightNotice"), ("IFD0", "Copyright"): return .copyright
        case ("IPTC", "Caption-Abstract"), ("IFD0", "ImageDescription"): return .description
        case ("IPTC", "Keywords"): return .keywords
        case ("ExifIFD", "DateTimeOriginal"): return .captureDate
        default: return nil
        }
    }

    /// EXIF keeps the clock, subsecond digits and UTC offset in three distinct tags.
    /// XMP stores them together. Never infer an offset from the local machine.
    private struct Capture {
        let clock: String
        let fraction: String?
        let offset: String?
        var full: String { clock + (fraction.map { "." + $0 } ?? "") + (offset ?? "") }

        init?(_ field: Field, fields: [Field]) {
            var text = trimmed(field.value)
            if field.id.group == "ExifIFD" {
                let components = fields.filter { $0.id.group == "ExifIFD" && !trimmed($0.value).isEmpty }
                let fractions = Set(components.filter { $0.id.name == "SubSecTimeOriginal" }.map { trimmed($0.value) })
                let offsets = Set(components.filter { $0.id.name == "OffsetTimeOriginal" }.map { trimmed($0.value) })
                guard fractions.count <= 1, offsets.count <= 1 else { return nil }
                if let fraction = fractions.first { text += "." + fraction }
                if let offset = offsets.first { text += offset }
            }
            guard let match = text.wholeMatch(of: /([0-9]{4})[:-]([0-9]{2})[:-]([0-9]{2})[ T]([0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,9}))?(Z|[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00))?/) else { return nil }
            clock = "\(match.1)-\(match.2)-\(match.3) \(match.4)"
            guard DateText.parse(clock + "Z") != nil else { return nil }
            fraction = match.5.map(String.init)
            offset = match.6 == "Z" ? "+00:00" : match.6.map(String.init)
        }

        func apply(to matches: [Field], fields: [Field], ext: String, changes: inout Changes) {
            for field in matches where field.id.group != "ExifIFD" && writable(field, in: fields) {
                if !trimmed(field.value).isEmpty {
                    guard let old = Capture(field, fields: fields), old.full != full,
                          old.offset == nil || offset != nil, old.fraction == nil || fraction != nil else { continue }
                }
                changes.edits[field.id] = full
            }
            let exif = fields.filter { $0.id.group == "ExifIFD" }
            // Only introduce a new EXIF block on known JPEG exports. Other files must
            // already expose an editable capture time before we can update it.
            let jpeg = ["jpg", "jpeg"].contains(ext) && fields.contains { $0.id == FieldID(group: "File", name: "FileType") && $0.value == "JPEG" }
            guard matches.contains(where: { $0.id.group == "ExifIFD" }) || (matches.isEmpty && jpeg) else { return }
            var pending = Changes()
            for (name, value) in [("DateTimeOriginal", Optional(clock)), ("SubSecTimeOriginal", fraction), ("OffsetTimeOriginal", offset)] {
                if let existing = exif.first(where: { $0.id.name == name }) {
                    guard writable(existing, in: exif) else { return }
                    if (value ?? "") == existing.value { continue }
                    guard let value else { return }
                    pending.edits[existing.id] = value
                } else if let value {
                    pending.additions.append(NewField(name: "ExifIFD:" + name, value: value))
                }
            }
            // The three fields form one timestamp. Never stage a partial update.
            changes.edits.merge(pending.edits) { _, new in new }
            changes.additions += pending.additions
        }
    }
}
