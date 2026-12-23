import Foundation
import ImageIO

public enum MetadataFile {
    private static let xmpExtensions: Set<String> = [
        "jpg", "jpeg", "png", "tif", "tiff", "heic", "heif", "webp", "gif", "avif", "jxl", "jp2", "psd", "dng",
        "mp4", "m4v", "m4a", "mov", "ai", "eps",
    ]
    private static let pdfPlaceholders = ["Title", "Author", "Subject", "Keywords", "Creator", "Producer", "CreateDate", "ModifyDate"]

    // MARK: Loading

    /// Strict inspection rejects incomplete ExifTool reads, including a present but unreadable sidecar.
    public static func load(_ url: URL, exiftool: ExifTool, strict: Bool = false) async throws -> [FieldSection] {
        let ext = url.pathExtension.lowercased()
        let content: [FieldSection]
        if let kind = OfficeKind(pathExtension: ext) {
            content = try loadOfficeSections(url, kind: kind)
        } else {
            content = try await exifSections(url, ext: ext, exiftool: exiftool, strict: strict)
        }
        return content + (try FileAttributes.sections(url))
    }

    /// Loads metadata sections for a chunk of files in parallel, batching ExifTool reads, companion `.xmp`
    /// sidecars, and `Group:all` writability checks into minimal IPC calls while producing identical results to `load`.
    public static func loadBatch(_ urls: [URL], exiftool: ExifTool, fastScan: Bool = false) async -> [URL: Result<[FieldSection], Error>] {
        guard !urls.isEmpty, !Task.isCancelled else { return [:] }
        if urls.count == 1, let only = urls.first,
           !fastScan || OfficeKind(pathExtension: only.pathExtension.lowercased()) != nil {
            do {
                return [only: .success(try await load(only, exiftool: exiftool))]
            } catch {
                return [only: .failure(error)]
            }
        }

        var results: [URL: Result<[FieldSection], Error>] = [:]
        results.reserveCapacity(urls.count)

        var officeItems: [(url: URL, kind: OfficeKind)] = []
        var exifURLs: [URL] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if let kind = OfficeKind(pathExtension: ext) {
                officeItems.append((url, kind))
            } else {
                exifURLs.append(url)
            }
        }

        // 1. Parse Office documents off-actor (pure Swift, zero ExifTool needed).
        if !officeItems.isEmpty {
            let officeResults: [(URL, Result<[FieldSection], Error>)] = await Task.detached(priority: .utility) {
                officeItems.map { item in
                    do {
                        let sections = try loadOfficeSections(item.url, kind: item.kind) + FileAttributes.sections(item.url)
                        return (item.url, .success(sections))
                    } catch {
                        return (item.url, .failure(error))
                    }
                }
            }.value
            for (url, res) in officeResults {
                results[url] = res
            }
        }

        guard !exifURLs.isEmpty else { return results }

        // 2. Batch-read all non-Office files via a single ExifTool IPC command.
        let rawFieldResults = await exiftool.readBatch(exifURLs, fastScan: fastScan)
        if Task.isCancelled { return [:] }

        // 3. Locate companion `.xmp` sidecars off-actor, then batch-read them in one read-only IPC call.
        let sidecarDiscovery: (byMedia: [URL: URL], unique: [URL]) = await Task.detached(priority: .utility) {
            var sidecarByMedia: [URL: URL] = [:]
            var uniqueSidecars: [URL] = []
            var seenSidecars: Set<URL> = []
            for url in exifURLs {
                if case .success = rawFieldResults[url], let sidecar = PhotoPeople.sidecarURL(for: url) {
                    sidecarByMedia[url] = sidecar
                    if seenSidecars.insert(sidecar).inserted {
                        uniqueSidecars.append(sidecar)
                    }
                }
            }
            return (sidecarByMedia, uniqueSidecars)
        }.value
        let sidecarByMedia = sidecarDiscovery.byMedia
        let sidecarFieldsByURL = sidecarDiscovery.unique.isEmpty ? [:] : await exiftool.readBatch(sidecarDiscovery.unique, readOnly: true)
        if Task.isCancelled { return [:] }

        // 4. Prepare per-file grouped sections off-actor (including PDF native info enrichment) and collect all groups.
        struct PreparedFile: Sendable {
            let url: URL
            let ext: String
            let locked: Bool
            let groups: [String]
            let byGroup: [String: [Field]]
            let sidecarSection: FieldSection?
        }

        let preparedOutcome: (prepared: [PreparedFile], failed: [(URL, Error)], allGroupPairs: [String]) = await Task.detached(priority: .utility) {
            var prepared: [PreparedFile] = []
            var failed: [(URL, Error)] = []
            var groupPairSet: Set<String> = []
            prepared.reserveCapacity(exifURLs.count)

            for url in exifURLs {
                guard let outcome = rawFieldResults[url] else {
                    failed.append((url, MetadataError.unreadable(detail: "ExifTool returned no result for \(url.lastPathComponent)")))
                    continue
                }
                switch outcome {
                case .failure(let error):
                    failed.append((url, error))
                case .success(let rawFields):
                    do {
                        let ext = url.pathExtension.lowercased()
                        let arranged = try arrangeExifFields(rawFields, url: url, ext: ext)
                        let sidecarResult = sidecarByMedia[url].flatMap { sidecarFieldsByURL[$0] }
                        let sidecarSection = try sidecarResult.flatMap {
                            try sidecarSectionForResult($0, existingFields: arranged.allFields, strict: false)
                        }
                        for g in arranged.groups {
                            groupPairSet.insert("\(g):all")
                        }
                        prepared.append(PreparedFile(
                            url: url,
                            ext: ext,
                            locked: arranged.locked,
                            groups: arranged.groups,
                            byGroup: arranged.byGroup,
                            sidecarSection: sidecarSection
                        ))
                    } catch {
                        failed.append((url, error))
                    }
                }
            }
            return (prepared, failed, Array(groupPairSet))
        }.value

        for (url, error) in preparedOutcome.failed {
            results[url] = .failure(error)
        }

        // 5. Resolve `Group:all` writability & per-file rejections ONCE for the entire chunk.
        let writableAllGroups = (try? await exiftool.writable(preparedOutcome.allGroupPairs)) ?? []
        let rejectedByURL = await exiftool.rejections(for: preparedOutcome.prepared.map(\.url))

        // 6. Finalize sections and attach POSIX FileAttributes in parallel off-actor.
        let finalized: [(URL, Result<[FieldSection], Error>)] = await Task.detached(priority: .utility) {
            let trailing = ExifTool.trailingGroups
            return preparedOutcome.prepared.map { item in
                let rejected = rejectedByURL[item.url] ?? []
                let deletable = writableAllGroups.subtracting(rejected)
                var sections = item.groups.map { g in
                    FieldSection(
                        title: g,
                        fields: item.byGroup[g] ?? [],
                        isGroupDeletable: !trailing.contains(g) && !ExifTool.isStructural(g) && !item.locked && (item.ext != "pdf" || pdfWritable(g))
                            && deletable.contains("\(g):all")
                    )
                }
                if let sidecarSection = item.sidecarSection {
                    if let insertIdx = sections.firstIndex(where: { trailing.contains($0.title) }) {
                        sections.insert(sidecarSection, at: insertIdx)
                    } else {
                        sections.append(sidecarSection)
                    }
                }
                do {
                    return (item.url, .success(sections + (try FileAttributes.sections(item.url))))
                } catch {
                    return (item.url, .failure(error))
                }
            }
        }.value

        for (url, res) in finalized {
            results[url] = res
        }

        return results
    }

    private static func loadOfficeSections(_ url: URL, kind: OfficeKind) throws -> [FieldSection] {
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
        return office
    }

    private static func arrangeExifFields(
        _ inputFields: [Field],
        url: URL,
        ext: String
    ) throws -> (groups: [String], byGroup: [String: [Field]], allFields: [Field], locked: Bool) {
        var fields = inputFields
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
        let combined = head + rest

        var order: [String] = []
        var byGroup: [String: [Field]] = [:]
        for f in combined {
            if byGroup[f.id.group] == nil { order.append(f.id.group) }
            byGroup[f.id.group, default: []].append(f)
        }
        // ExifTool computes these values from a Perl hash. Different workers enumerate
        // the same derived fields in different orders, even on consecutive identical reads.
        byGroup["Composite"]?.sort { ($0.id.name, $0.id.copy) < ($1.id.name, $1.id.copy) }
        let trailing = ExifTool.trailingGroups
        let groups = order.filter { !trailing.contains($0) } + ["File", "Composite"].filter { order.contains($0) }
        return (groups, byGroup, combined, locked)
    }

    private static func exifSections(_ url: URL, ext: String, exiftool: ExifTool, strict: Bool) async throws -> [FieldSection] {
        let fields = try await exiftool.read(url, strict: strict)
        let arranged = try arrangeExifFields(fields, url: url, ext: ext)
        let trailing = ExifTool.trailingGroups
        let deletable = try await exiftool.writable(arranged.groups.map { "\($0):all" }).subtracting(exiftool.rejections(for: url))
        var sections = arranged.groups.map { g in
            FieldSection(
                title: g, fields: arranged.byGroup[g] ?? [],
                isGroupDeletable: !trailing.contains(g) && !ExifTool.isStructural(g) && !arranged.locked && (ext != "pdf" || pdfWritable(g))
                    && deletable.contains("\(g):all"))
        }

        if let sidecarSection = try await loadSidecarSection(for: url, existingFields: arranged.allFields, exiftool: exiftool, strict: strict) {
            if let insertIdx = sections.firstIndex(where: { trailing.contains($0.title) }) {
                sections.insert(sidecarSection, at: insertIdx)
            } else {
                sections.append(sidecarSection)
            }
        }
        return sections
    }

    /// Reads companion `.xmp` sidecar metadata (e.g. Apple Photos "Export IPTC as XMP" or Lightroom sidecars)
    /// as a read-only section so people, titles, descriptions, keywords, and locations stored in the sidecar
    /// are immediately visible alongside the media file.
    private static func loadSidecarSection(for url: URL, existingFields: [Field], exiftool: ExifTool, strict: Bool) async throws -> FieldSection? {
        guard let sidecar = PhotoPeople.sidecarURL(for: url) else { return nil }
        let result: Result<[Field], Error>
        do {
            result = .success(try await exiftool.read(sidecar, strict: strict))
        } catch {
            result = .failure(error)
        }
        return try sidecarSectionForResult(result, existingFields: existingFields, strict: strict)
    }

    /// Normal reads tolerate damaged sidecars. A resource limit must still fail the row
    /// so an incomplete inspection cannot be cached as a successful scan.
    private static func sidecarSectionForResult(
        _ result: Result<[Field], Error>, existingFields: [Field], strict: Bool
    ) throws -> FieldSection? {
        switch result {
        case let .success(raw):
            return buildSidecarSection(from: raw, existingFields: existingFields)
        case let .failure(error):
            if case MetadataError.tooLarge = error { throw error }
            if strict || error is CancellationError { throw error }
            return nil
        }
    }

    private static func buildSidecarSection(from raw: [Field], existingFields: [Field]) -> FieldSection? {
        let existingPairs = Set(existingFields.compactMap { field -> String? in
            let v = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty else { return nil }
            return "\(field.id.name)\u{0}\(v)"
        })

        var seenNames: [String: Int] = [:]
        var sidecarFields: [Field] = []
        for field in raw {
            guard field.id.group.hasPrefix("XMP") || field.id.group.hasPrefix("IPTC") else { continue }
            if field.id.group == "XMP-x" && field.id.name == "XMPToolkit" { continue }
            let trimmed = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if existingPairs.contains("\(field.id.name)\u{0}\(trimmed)") { continue }

            let copy = seenNames[field.id.name, default: 0]
            seenNames[field.id.name] = copy + 1
            sidecarFields.append(Field(
                id: FieldID(group: PhotoPeople.sidecarSectionTitle, name: field.id.name, copy: copy),
                value: field.value,
                isEditable: false,
                isDeletable: false,
                kind: field.kind,
                label: field.label
            ))
        }
        guard !sidecarFields.isEmpty else { return nil }
        return FieldSection(title: PhotoPeople.sidecarSectionTitle, fields: sidecarFields, isGroupDeletable: false)
    }

    private static func pdfWritable(_ group: String) -> Bool { group == "PDF" || group.hasPrefix("XMP") }

    private static let officeFieldNames: [String] = Array(Set(OfficeNames.summary + OfficeNames.document + [
        "Application", "AppVersion", "Template", "RevisionNumber", "LastPrinted",
        "Pages", "Words", "Characters", "Lines", "Paragraphs", "Slides",
        "HyperlinkBase", "ContentStatus", "ContentType", "Language",
    ])).sorted()

    /// Names that can be offered when adding a field. Cached and shared to avoid per-document copies.
    public static func fieldNames(for url: URL, exiftool: ExifTool) async -> [String] {
        if OfficeKind(pathExtension: url.pathExtension) != nil {
            return officeFieldNames
        }
        return (try? await exiftool.sortedTagNames()) ?? []
    }

    static let embeddedImageByteLimit = 8 << 20

    /// Extracts only images small enough for preview and thumbnail comparison.
    public static func embeddedImage(_ url: URL, field: Field, exiftool: ExifTool) async -> Data? {
        guard !Task.isCancelled, field.kind == .binary else { return nil }
        // A declared size can save a subprocess, but never authorizes unbounded reads.
        let prefix = "(Binary data "
        if field.value.hasPrefix(prefix) {
            let digits = field.value.dropFirst(prefix.count).prefix(20).prefix(while: \.isNumber)
            guard digits.count < 20, let size = Int(digits), (1...embeddedImageByteLimit).contains(size) else { return nil }
        }

        let data: Data?
        if let kind = OfficeKind(pathExtension: url.pathExtension.lowercased()), field.id.name == "Thumbnail" {
            data = try? officeThumbnail(url, kind: kind)
        } else {
            data = await exiftool.binary(url, tag: "\(field.id.group):\(field.id.name)")
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !Task.isCancelled, let data, data.count <= embeddedImageByteLimit,
              let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        // Comparison uses the first frame, while display uses the primary one.
        for index in Set([0, CGImageSourceGetPrimaryImageIndex(source)]) {
            guard (0..<CGImageSourceGetCount(source)).contains(index),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, index, options) as NSDictionary?,
                  let width = props[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
                  let height = props[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height),
                  width * height <= 16 << 20 else { return nil }
        }
        return data
    }

    private static func officeThumbnail(_ url: URL, kind: OfficeKind) throws -> Data? {
        // The Office parsers require the whole container. Bound that read independently of the entry.
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size > 0, size <= 64 << 20 else { return nil }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: Int(size)), data.count == size, !Task.isCancelled else { return nil }
        let bytes = [UInt8](data)
        if kind == .ooxml { return OOXML.thumbnailBytes(bytes, limit: embeddedImageByteLimit) }
        let compound = try CompoundFile(bytes: bytes)
        guard let idx = compound.streamIndex(named: "\u{05}SummaryInformation"),
              let prop = try PropertySet(bytes: compound.read(idx)).property(0, 17),
              prop.raw.count <= embeddedImageByteLimit else { return nil }
        return extractEmbeddedImageBytes(prop.raw)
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
    /// `beforeCommit` can withdraw an operation after staging, immediately before the first
    /// mutation. Once admitted, the transaction finishes or rolls back without interruption.
    /// Returns the removed fields that are still in the file; from then on they load as read-only.
    @discardableResult
    public static func save(_ url: URL, _ changes: Changes, exiftool: ExifTool,
                            beforeCommit: (@Sendable () throws -> Void)? = nil) async throws -> [FieldID] {
        guard !changes.isEmpty else { return [] }
        try Task.checkCancellation()
        let original = try FileAttributes.times(url, requireRegular: true)
        let (system, content) = changes.partitioned { $0 == FileAttributes.systemGroup || $0 == FileAttributes.xattrGroup }
        let edits = try FileAttributes.SystemEdits(system)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-\(UUID().uuidString)")
        if !content.isEmpty {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        defer { if !content.isEmpty { try? FileManager.default.removeItem(at: work) } }
        var produced = content.hasFieldChanges ? try await produce(url, content, exiftool: exiftool, work: work) : nil
        if content.removeHistory {
            guard HistoryCleaner.supports(url) else { throw MetadataError.unsupportedStructure(detail: "History") }
            if let cleaned = try HistoryCleaner.clean([UInt8](Data(contentsOf: produced ?? url)), pathExtension: url.pathExtension) {
                let target = work.appendingPathComponent("history").appendingPathExtension(url.pathExtension)
                try Data(cleaned).write(to: target)
                produced = target
            }
            guard let history = ChangeHistory.read(produced ?? url), !history.hasRecordedChanges else {
                throw MetadataError.historyWouldChangeContent
            }
        }
        let unremoved = try await leftovers(content.deletions, in: produced ?? url, exiftool: exiftool)
        if produced != nil || !system.isEmpty {
            try FileAttributes.commit(url, with: produced, original: original, edits: edits) { _ in
                try beforeCommit?()
            }
        }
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
            // ExifTool writes PDFs as an appended update and keeps the superseded objects, so
            // removed values would stay recoverable. It is only trusted with pure additions and edits.
            if changes.removesValues {
                throw (try? PDFFile(bytes: bytes))?.isEncrypted == true ? MetadataError.encryptedPDF : MetadataError.pdfRemovalUnverifiable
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
        guard prints.count == 2, let before = prints.first, let after = prints.last else {
            throw MetadataError.unreadable(detail: "Missing fingerprints")
        }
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
            guard let group = parts.first else { throw MetadataError.invalidTagName(f.name) }
            if parts.count == 2, group.hasPrefix("XMP") {
                xmp.additions.append(f)
            } else if parts.count == 1 || group == "PDF", let tag = parts.last {
                sets.append(.set(tag: tag, text: f.value))
            } else {
                throw unsupported(group)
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
        _ = try FileAttributes.times(copy, requireRegular: true)
        return copy
    }
}
