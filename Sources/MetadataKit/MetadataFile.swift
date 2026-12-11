import Foundation

public enum MetadataFile {
    private static let xmpExtensions: Set<String> = [
        "jpg", "jpeg", "png", "tif", "tiff", "heic", "heif", "webp", "gif", "avif", "jxl", "jp2", "psd", "dng",
        "mp4", "m4v", "m4a", "mov", "ai", "eps",
    ]
    private static let pdfPlaceholders = ["Title", "Author", "Subject", "Keywords", "Creator", "Producer", "CreateDate", "ModifyDate"]

    // MARK: Loading

    public static func load(_ url: URL, exiftool: ExifTool) async throws -> [FieldSection] {
        let ext = url.pathExtension.lowercased()
        let content: [FieldSection]
        if let kind = OfficeKind(pathExtension: ext) {
            let bytes = try [UInt8](Data(contentsOf: url))
            let entries = try kind == .ooxml ? OOXML.read(bytes) : OLE.read(bytes)
            var office = [OfficeSection.summary, OfficeSection.document, OfficeSection.custom].compactMap { section in
                let fields = entries.filter { $0.section == section }.map {
                    Field(id: FieldID(group: section, name: $0.name), value: $0.value, isEditable: $0.editable, isDeletable: $0.deletable)
                }
                return fields.isEmpty ? nil : FieldSection(title: section, fields: fields)
            }
            if kind == .ooxml {
                let extras = OOXML.readExtras(bytes)
                if !extras.isEmpty { office.append(FieldSection(title: "OOXML", fields: extras)) }
            } else if let compound = try? CompoundFile(bytes: bytes) {
                let msdoc = MSDoc.read(compound)
                if !msdoc.isEmpty { office.append(FieldSection(title: MSDoc.group, fields: msdoc)) }
            }
            content = office
        } else {
            content = try await exifSections(url, ext: ext, exiftool: exiftool)
        }
        return content + (try FileAttributes.sections(url))
    }

    private static func exifSections(_ url: URL, ext: String, exiftool: ExifTool) async throws -> [FieldSection] {
        var fields = try await exiftool.read(url)
        var placeholders: [FieldID] = []
        var locked = false
        if ext == "pdf" {
            // A PDF stores metadata only in its Info dictionary and XMP; other groups ExifTool
            // reports (IPTC or EXIF inside embedded Photoshop data, for example) are read-only.
            let bytes = try [UInt8](Data(contentsOf: url))
            locked = PDFMetadata.isSigned(bytes)
            for k in fields.indices where locked || !pdfWritable(fields[k].id.group) {
                fields[k].isEditable = false
                fields[k].isDeletable = false
            }
            placeholders = locked ? [] : pdfPlaceholders.map { FieldID(group: "PDF", name: $0) }
            if !locked, let info = PDFMetadata.info(bytes) {
                // Info entries are written natively; everything else in the PDF group describes the file.
                let byTag = Dictionary(info.map { ($0.tag, $0) }, uniquingKeysWith: { a, _ in a })
                for k in fields.indices where fields[k].id.group == "PDF" && fields[k].id.copy == 0 {
                    let entry = byTag[fields[k].id.name]
                    fields[k].isEditable = entry?.editable == true && fields[k].kind != .binary
                    fields[k].isDeletable = entry != nil
                }
                for e in info where !fields.contains(where: { $0.id.group == "PDF" && $0.id.name == e.tag }) {
                    fields.append(Field(id: FieldID(group: "PDF", name: e.tag), value: e.text, isEditable: e.editable, isDeletable: true))
                }
            }
        } else if xmpExtensions.contains(ext) {
            placeholders = ["Title", "Creator", "Description", "Subject", "Rights"].map { FieldID(group: "XMP-dc", name: $0) }
        }
        let head = placeholders.map { id in
            fields.first { $0.id == id } ?? Field(id: id, value: "", isEditable: true, isDeletable: false)
        }
        let rest = fields.filter { f in !placeholders.contains(f.id) }

        var order: [String] = []
        var byGroup: [String: [Field]] = [:]
        for f in head + rest {
            if byGroup[f.id.group] == nil { order.append(f.id.group) }
            byGroup[f.id.group, default: []].append(f)
        }
        let trailing = ExifTool.trailingGroups
        let groups = order.filter { !trailing.contains($0) } + ["File", "Composite"].filter { order.contains($0) }
        let deletable = try await exiftool.writable(groups.map { "\($0):all" }).subtracting(exiftool.rejections(for: url))
        return groups.map { g in
            FieldSection(
                title: g, fields: byGroup[g]!,
                isGroupDeletable: !trailing.contains(g) && !ExifTool.isStructural(g) && !locked && (ext != "pdf" || pdfWritable(g))
                    && deletable.contains("\(g):all"))
        }
    }

    private static func pdfWritable(_ group: String) -> Bool { group == "PDF" || group.hasPrefix("XMP") }

    /// Names that can be offered when adding a field.
    public static func fieldNames(for url: URL, exiftool: ExifTool) async -> [String] {
        if OfficeKind(pathExtension: url.pathExtension) != nil {
            return Array(Set(OfficeNames.summary + OfficeNames.document + [
                "Application", "AppVersion", "Template", "RevisionNumber", "LastPrinted",
                "Pages", "Words", "Characters", "Lines", "Paragraphs", "Slides",
                "HyperlinkBase", "ContentStatus", "ContentType", "Language",
            ])).sorted()
        }
        return ((try? await exiftool.tagNames()) ?? []).sorted()
    }

    /// Extracts embedded preview or cover image bytes for a binary image field, when readable.
    public static func embeddedImage(_ url: URL, field: Field, exiftool: ExifTool) async -> Data? {
        guard field.kind == .binary else { return nil }
        let ext = url.pathExtension.lowercased()
        if let kind = OfficeKind(pathExtension: ext), field.id.name == "Thumbnail" {
            guard let bytes = try? [UInt8](Data(contentsOf: url)) else { return nil }
            if kind == .ooxml { return OOXML.thumbnailBytes(bytes) }
            if let compound = try? CompoundFile(bytes: bytes),
               let idx = compound.streamIndex(named: "\u{05}SummaryInformation"),
               let set = try? PropertySet(bytes: compound.read(idx)),
               let prop = set.property(0, 17) {
                return extractEmbeddedImageBytes(prop.raw)
            }
            return nil
        }
        return await exiftool.binary(url, tag: "\(field.id.group):\(field.id.name)")
    }

    private static func extractEmbeddedImageBytes(_ raw: [UInt8]) -> Data? {
        // Scan VT_CF clipboard payload for embedded JPEG or PNG signatures.
        if raw.count > 12 {
            for i in 0..<(raw.count - 4) {
                if raw[i] == 0xFF, raw[i + 1] == 0xD8, raw[i + 2] == 0xFF {
                    return Data(raw[i...])
                }
                if raw[i] == 0x89, raw[i + 1] == 0x50, raw[i + 2] == 0x4E, raw[i + 3] == 0x47 {
                    return Data(raw[i...])
                }
            }
        }
        return nil
    }

    // MARK: Saving

    public static func save(_ url: URL, changes: [FieldID: String], exiftool: ExifTool) async throws {
        try await save(url, Changes(edits: changes), exiftool: exiftool)
    }

    /// Writes the changes so that only metadata differs: the contents are replaced in place,
    /// and the file's dates, attributes and identity are kept unless edited explicitly.
    /// Returns the removed fields that are still in the file; from then on they load as read-only.
    @discardableResult
    public static func save(_ url: URL, _ changes: Changes, exiftool: ExifTool) async throws -> [FieldID] {
        guard !changes.isEmpty else { return [] }
        let original = try FileAttributes.times(url)
        let (system, content) = changes.partitioned { $0 == FileAttributes.systemGroup || $0 == FileAttributes.xattrGroup }
        var unremoved: [FieldID] = []
        if !content.isEmpty {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            var produced = content.hasFieldChanges ? try await produce(url, content, exiftool: exiftool, work: work) : nil
            if content.removeHistory,
               let cleaned = try HistoryCleaner.clean([UInt8](Data(contentsOf: produced ?? url)), pathExtension: url.pathExtension) {
                let target = work.appendingPathComponent("without-history-" + url.lastPathComponent)
                try Data(cleaned).write(to: target)
                produced = target
            }
            unremoved = try await leftovers(content.deletions, in: produced ?? url, exiftool: exiftool)
            if let produced { try FileAttributes.overwrite(url, with: produced, times: original) }
        }
        try FileAttributes.apply(system, to: url, original: original)
        await exiftool.reject(unremoved, in: url)
        return unremoved
    }

    /// Removed fields still present in the written file. A writer can accept a tag and still leave it
    /// (ExifTool does for some trailers), so removal is confirmed by reading the result back.
    private static func leftovers(_ deletions: Set<FieldID>, in url: URL, exiftool: ExifTool) async throws -> [FieldID] {
        guard !deletions.isEmpty else { return [] }
        let fields = try await load(url, exiftool: exiftool).flatMap(\.fields).filter { !$0.value.isEmpty }
        return deletions.filter { id in
            fields.contains { f in
                f.id.group == id.group && (id.name == "all" ? f.isDeletable : f.id.name == id.name)
            }
        }.sorted { ($0.group, $0.name) < ($1.group, $1.name) }
    }

    /// Writes the edited file into `work`; nil when the result is byte-identical to the original.
    private static func produce(_ url: URL, _ changes: Changes, exiftool: ExifTool, work: URL) async throws -> URL? {
        let ext = url.pathExtension.lowercased()
        let target = work.appendingPathComponent(url.lastPathComponent)

        if let kind = OfficeKind(pathExtension: ext) {
            var list: [OfficeChange] = []
            for (id, value) in changes.edits { list.append(OfficeChange(group: id.group, name: id.name, value: value.isEmpty ? nil : value)) }
            for id in changes.deletions { list.append(OfficeChange(group: id.group, name: id.name, value: nil)) }
            for f in changes.additions where !f.name.isEmpty {
                list.append(OfficeChange(group: "", name: f.name, value: f.value.isEmpty ? nil : f.value))
            }
            let bytes = try [UInt8](Data(contentsOf: url))
            let updated = try kind == .ooxml ? OOXML.write(bytes, changes: list) : OLE.write(bytes, changes: list)
            guard updated != bytes else { return nil }
            try Data(updated).write(to: target)
            return target
        }

        if ext == "pdf" {
            let bytes = try [UInt8](Data(contentsOf: url))
            if PDFMetadata.isSigned(bytes) {
                throw MetadataError.signedPDF
            }
            if PDFMetadata.info(bytes) != nil {
                let updated = try await writePDF(url, bytes, changes, exiftool: exiftool, work: work)
                guard updated != bytes else { return nil }
                try Data(updated).write(to: target)
                return target
            }
        }

        let written = try await writeWithExifTool(url, changes, exiftool: exiftool, work: work)
        if ext == "pdf" {
            let scrubbed = PDFMetadata.scrubExifToolMarkers(try [UInt8](Data(contentsOf: written)))
            try Data(scrubbed).write(to: written)
        }
        return written
    }

    /// Lets ExifTool write a copy, then repeats the write with fixes if ExifTool left its own
    /// marks: a new XMP toolkit string, or an IPTC digest that no longer matches the IPTC.
    private static func writeWithExifTool(_ url: URL, _ changes: Changes, exiftool: ExifTool, work: URL) async throws -> URL {
        let args = try ExifTool.arguments(changes)
        let first = try scratchCopy(of: url, in: work, named: "first")
        try await exiftool.write(first, arguments: args)

        let prints = try await exiftool.fingerprints([url, first])
        let before = prints[0], after = prints[1]
        var fixes: [String] = []
        if after.toolkit != before.toolkit, !touchesToolkit(changes) { fixes.append("-XMP-x:XMPToolkit=\(before.toolkit ?? "")") }
        if let digest = before.digest, digest == before.currentDigest, after.currentDigest != before.currentDigest,
           after.digest != after.currentDigest {
            fixes.append("-Photoshop:IPTCDigest=new")
        }
        guard !fixes.isEmpty else { return first }
        let second = try scratchCopy(of: url, in: work, named: "second")
        try await exiftool.write(second, arguments: args + fixes)
        return second
    }

    private static func writePDF(_ url: URL, _ bytes: [UInt8], _ changes: Changes, exiftool: ExifTool, work: URL) async throws -> [UInt8] {
        var clear = false
        var removals: [PDFMetadata.InfoChange] = []
        var sets: [PDFMetadata.InfoChange] = []
        var xmp = Changes()
        func unsupported(_ group: String) -> Error { MetadataError.pdfCannotStore(group: group) }

        for id in changes.deletions {
            if id.group == "PDF" {
                if id.name == "all" { clear = true } else { removals.append(.remove(tag: id.name)) }
            } else if id.group.hasPrefix("XMP") {
                xmp.deletions.insert(id)
            } else {
                throw unsupported(id.group)
            }
        }
        for (id, value) in changes.edits {
            if id.group == "PDF" {
                sets.append(value.isEmpty ? .remove(tag: id.name) : .set(tag: id.name, text: value))
            } else if id.group.hasPrefix("XMP") {
                xmp.edits[id] = value
            } else {
                throw unsupported(id.group)
            }
        }
        for f in changes.additions where !f.name.isEmpty {
            let parts = f.name.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0].hasPrefix("XMP") {
                xmp.additions.append(f)
            } else if parts.count == 1 || parts[0] == "PDF", let tag = parts.last {
                sets.append(.set(tag: tag, text: f.value))
            } else {
                throw unsupported(parts[0])
            }
        }

        var packet: [UInt8]?
        if !xmp.isEmpty {
            // ExifTool composes the new packet on a copy; only the packet itself is kept.
            let scratch = try scratchCopy(of: url, in: work, named: "xmp")
            var args = try ExifTool.arguments(xmp)
            if !touchesToolkit(xmp) { args.append("-XMP-x:XMPToolkit=\(try await exiftool.fingerprints([url]).first?.toolkit ?? "")") }
            try await exiftool.write(scratch, arguments: args)
            packet = try await exiftool.xmp(scratch)
        }
        return try PDFMetadata.write(bytes, info: (clear ? [.removeAll] : []) + removals + sets, xmp: packet)
    }

    /// True when the user edits the XMP toolkit string themselves.
    private static func touchesToolkit(_ changes: Changes) -> Bool {
        changes.edits.keys.contains { $0.group == "XMP-x" } || changes.deletions.contains { $0.group == "XMP-x" || $0.group == "XMP" }
            || changes.additions.contains { $0.name.hasSuffix("XMPToolkit") }
    }

    private static func scratchCopy(of url: URL, in work: URL, named name: String) throws -> URL {
        let dir = work.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }
}
