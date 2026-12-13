import Foundation

enum OLE {
    private static let summaryName = "\u{05}SummaryInformation"
    private static let documentName = "\u{05}DocumentSummaryInformation"

    private struct Known {
        var stream: String
        var id: Int
        var name: String
        var section: String
        var kind: PropertySet.Kind?
    }

    private static func s(_ id: Int, _ name: String, _ section: String, _ kind: PropertySet.Kind?) -> Known {
        Known(stream: summaryName, id: id, name: name, section: section, kind: kind)
    }

    private static func d(_ id: Int, _ name: String, _ section: String, _ kind: PropertySet.Kind?) -> Known {
        Known(stream: documentName, id: id, name: name, section: section, kind: kind)
    }

    private static let known: [Known] = {
        let sum = OfficeSection.summary, doc = OfficeSection.document
        return [
            s(1, "CodePage", doc, nil), s(2, "Title", sum, .string), s(3, "Subject", sum, .string),
            s(4, "Author", sum, .string), s(5, "Keywords", sum, .string), s(6, "Comments", sum, .string),
            s(7, "Template", doc, .string), s(8, "LastModifiedBy", sum, .string), s(9, "RevisionNumber", sum, .string),
            s(10, "TotalEditTime", doc, .duration), s(11, "LastPrinted", sum, .date), s(12, "CreateDate", sum, .date),
            s(13, "ModifyDate", sum, .date), s(14, "Pages", doc, .int), s(15, "Words", doc, .int),
            s(16, "Characters", doc, .int), s(17, "Thumbnail", sum, nil), s(18, "Application", doc, .string),
            s(19, "DocSecurity", doc, .int),
            d(2, "Category", sum, .string), d(3, "PresentationFormat", doc, .string), d(4, "Bytes", doc, .int),
            d(5, "Lines", doc, .int), d(6, "Paragraphs", doc, .int), d(7, "Slides", doc, .int), d(8, "Notes", doc, .int),
            d(9, "HiddenSlides", doc, .int), d(10, "MMClips", doc, .int), d(11, "ScaleCrop", doc, .bool),
            d(12, "HeadingPairs", doc, nil), d(13, "TitlesOfParts", doc, nil), d(14, "Manager", doc, .string),
            d(15, "Company", doc, .string), d(16, "LinksUpToDate", doc, .bool), d(17, "CharactersWithSpaces", doc, .int),
            d(19, "SharedDoc", doc, .bool), d(20, "HyperlinkBase", doc, .string), d(21, "HLinks", doc, nil),
            d(22, "HyperlinksChanged", doc, .bool), d(23, "AppVersion", doc, .int), d(24, "DigSig", doc, nil),
            d(26, "ContentType", doc, .string), d(27, "ContentStatus", doc, .string), d(28, "Language", doc, .string),
            d(29, "DocVersion", doc, .string),
        ]
    }()

    private static func entryName(_ stream: String, _ id: Int) -> String {
        known.first { $0.stream == stream && $0.id == id }?.name ?? "\(stream == summaryName ? "Property" : "DocProperty") \(id)"
    }

    private static func resolve(_ name: String) -> Known? {
        if let k = known.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return k }
        for (prefix, stream) in [("Property ", summaryName), ("DocProperty ", documentName)] where name.hasPrefix(prefix) {
            if let id = Int(name.dropFirst(prefix.count)) { return Known(stream: stream, id: id, name: name, section: "", kind: nil) }
        }
        return nil
    }

    // MARK: Reading

    static func read(_ bytes: [UInt8]) throws -> [OfficeEntry] {
        let file = try CompoundFile(bytes: bytes)
        var entries: [OfficeEntry] = []
        var seen = Set<String>()

        for stream in [summaryName, documentName] {
            guard let index = file.streamIndex(named: stream) else { continue }
            let set = try PropertySet(bytes: file.read(index))
            guard let section = set.sections.first else { throw MetadataError.malformed(detail: "Missing property section") }
            for p in section.properties where p.id != 0 && !(stream == documentName && p.id == 1) {
                let k = known.first { $0.stream == stream && $0.id == p.id }
                let name = entryName(stream, p.id)
                guard seen.insert(name).inserted else { continue }
                var (text, editable) = set.describe(0, p)
                if k?.kind == .duration, let ticks = set.filetimeTicks(0, p.id) {
                    let minutes = (Double(ticks) / 600_000_000 * 100).rounded() / 100
                    text = ticks == 0 ? "0" : (minutes == minutes.rounded() ? String(Int(minutes)) : String(minutes))
                }
                if k != nil, k?.kind == nil { editable = false }
                entries.append(OfficeEntry(
                    section: k?.section ?? OfficeSection.document, name: name, value: text, editable: editable,
                    deletable: p.id != 1))
            }
            if stream == documentName {
                for c in set.customProperties() {
                    guard let p = set.property(1, c.id) else { continue }
                    let (text, editable) = set.describe(1, p)
                    entries.append(OfficeEntry(section: OfficeSection.custom, name: c.name, value: text, editable: editable, deletable: true))
                }
            }
        }
        return OfficeNames.arrange(entries)
    }

    // MARK: Writing

    static func write(_ bytes: [UInt8], changes: [OfficeChange]) throws -> [UInt8] {
        var file = try CompoundFile(bytes: bytes)
        var sets: [String: (index: Int, original: [UInt8], set: PropertySet)] = [:]

        func load(_ stream: String, for name: String) throws -> Void {
            if sets[stream] != nil { return }
            guard let i = file.streamIndex(named: stream) else {
                throw MetadataError.noPlaceToStore(field: name)
            }
            let original = try file.read(i)
            sets[stream] = (i, original, try PropertySet(bytes: original))
        }

        for change in changes {
            let name = change.name
            let value = change.value.flatMap { $0.isEmpty ? nil : $0 }
            let target = change.group == OfficeSection.custom ? nil : resolve(name)

            if target?.name == "CodePage" {
                throw MetadataError.codePageLocked
            }
            guard let target else {
                try load(documentName, for: name)
                if let value {
                    try sets[documentName]?.set.setCustom(name: name, value: value)
                } else {
                    try sets[documentName]?.set.removeCustom(name: name)
                }
                continue
            }

            if value == nil {
                if sets[target.stream] == nil, file.streamIndex(named: target.stream) == nil { continue }
                try load(target.stream, for: name)
                sets[target.stream]?.set.remove(0, target.id)
                continue
            }
            guard let text = value else { continue }
            try load(target.stream, for: name)
            if target.kind == nil, sets[target.stream]?.set.property(0, target.id) == nil {
                throw MetadataError.notEditable(field: name)
            }
            try sets[target.stream]?.set.setValue(0, target.id, text, kind: target.kind, label: name)
        }

        for (_, entry) in sets {
            let updated = entry.set.serialized()
            if updated != entry.original { try file.write(entry.index, updated) }
        }
        return file.bytes
    }
}
