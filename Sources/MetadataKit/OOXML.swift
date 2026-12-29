import Foundation

private let nsDC = "http://purl.org/dc/elements/1.1/"
private let nsTerms = "http://purl.org/dc/terms/"
private let nsCP = "http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
private let nsXSI = "http://www.w3.org/2001/XMLSchema-instance"
private let nsApp = "http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"
private let nsCustom = "http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"
private let nsVT = "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"
private let nsRels = "http://schemas.openxmlformats.org/package/2006/relationships"
private let userFmtid = "{D5CDD505-2E9C-101B-9397-08002B2CF9AE}"

/// ISO 29500 Strict uses its own namespaces for the extended and custom property parts.
private let strictNamespaces = [
    nsApp: "http://purl.oclc.org/ooxml/officeDocument/extendedProperties",
    nsCustom: "http://purl.oclc.org/ooxml/officeDocument/customProperties",
    nsVT: "http://purl.oclc.org/ooxml/officeDocument/docPropsVTypes",
]
private let transitionalNamespaces = Dictionary(uniqueKeysWithValues: strictNamespaces.map { ($1, $0) })

private func canonical(_ ns: String) -> String { transitionalNamespaces[ns] ?? ns }

enum OOXML {
    private enum Part: CaseIterable {
        case core, app, custom

        var path: String {
            switch self {
            case .core: "docProps/core.xml"
            case .app: "docProps/app.xml"
            case .custom: "docProps/custom.xml"
            }
        }

        func relType(strict: Bool) -> String {
            switch self {
            case .core: "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties"
            case .app:
                strict ? "http://purl.oclc.org/ooxml/officeDocument/relationships/extendedProperties"
                    : "http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties"
            case .custom:
                strict ? "http://purl.oclc.org/ooxml/officeDocument/relationships/customProperties"
                    : "http://schemas.openxmlformats.org/officeDocument/2006/relationships/custom-properties"
            }
        }

        var contentType: String {
            switch self {
            case .core: "application/vnd.openxmlformats-package.core-properties+xml"
            case .app: "application/vnd.openxmlformats-officedocument.extended-properties+xml"
            case .custom: "application/vnd.openxmlformats-officedocument.custom-properties+xml"
            }
        }

        func template(strict: Bool) -> String {
            let head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
            func ns(_ n: String) -> String { strict ? strictNamespaces[n] ?? n : n }
            switch self {
            case .core:
                return head + "<cp:coreProperties xmlns:cp=\"\(nsCP)\" xmlns:dc=\"\(nsDC)\" xmlns:dcterms=\"\(nsTerms)\" xmlns:xsi=\"\(nsXSI)\"></cp:coreProperties>"
            case .app:
                return head + "<Properties xmlns=\"\(ns(nsApp))\"></Properties>"
            case .custom:
                return head + "<Properties xmlns=\"\(ns(nsCustom))\" xmlns:vt=\"\(ns(nsVT))\"></Properties>"
            }
        }
    }

    private enum DateKind { case w3cdtf, plain }

    private struct Known {
        var name: String
        var section: String
        var ns: String
        var prefix: String
        var local: String
        var date: DateKind?
    }

    private static func core(_ name: String, _ ns: String, _ prefix: String, _ local: String, _ date: DateKind? = nil) -> Known {
        Known(name: name, section: OfficeSection.summary, ns: ns, prefix: prefix, local: local, date: date)
    }

    private static func app(_ name: String, _ local: String? = nil) -> Known {
        Known(name: name, section: OfficeSection.document, ns: nsApp, prefix: "", local: local ?? name, date: nil)
    }

    private static let coreKnown: [Known] = [
        core("Title", nsDC, "dc", "title"),
        core("Subject", nsDC, "dc", "subject"),
        core("Author", nsDC, "dc", "creator"),
        core("Keywords", nsCP, "cp", "keywords"),
        core("Comments", nsDC, "dc", "description"),
        core("Category", nsCP, "cp", "category"),
        core("LastModifiedBy", nsCP, "cp", "lastModifiedBy"),
        core("CreateDate", nsTerms, "dcterms", "created", .w3cdtf),
        core("ModifyDate", nsTerms, "dcterms", "modified", .w3cdtf),
        core("LastPrinted", nsCP, "cp", "lastPrinted", .plain),
        core("RevisionNumber", nsCP, "cp", "revision"),
        core("ContentStatus", nsCP, "cp", "contentStatus"),
        core("ContentType", nsCP, "cp", "contentType"),
        core("Version", nsCP, "cp", "version"),
        core("Language", nsDC, "dc", "language"),
        core("Identifier", nsDC, "dc", "identifier"),
    ]

    private static let appKnown: [Known] = [
        app("Manager"), app("Company"), app("Application"), app("AppVersion"), app("DocSecurity"), app("Template"),
        app("TotalEditTime", "TotalTime"), app("Pages"), app("Words"), app("Characters"), app("CharactersWithSpaces"),
        app("Lines"), app("Paragraphs"), app("Slides"), app("Notes"), app("HiddenSlides"), app("MMClips"),
        app("PresentationFormat"), app("ScaleCrop"), app("LinksUpToDate"), app("SharedDoc"), app("HyperlinkBase"),
        app("HyperlinksChanged"), app("HeadingPairs"), app("TitlesOfParts"), app("HLinks"), app("DigSig"),
    ]

    private static func known(_ part: Part) -> [Known] { part == .core ? coreKnown : appKnown }

    // MARK: Reading

    static func read(_ bytes: [UInt8]) throws -> [OfficeEntry] {
        let zip = try ZipArchive(bytes: bytes)
        let paths = try partPaths(zip)
        var entries: [OfficeEntry] = []

        for part in [Part.core, .app] {
            let children = try paths[part].flatMap { try zip.read($0) }.map(PartXML.children) ?? []
            var seen = Set<String>()
            var found: [OfficeEntry] = []
            for c in children {
                let k = known(part).first { $0.ns == canonical(c.ns) && $0.local == c.local }
                let name = k?.name ?? c.local
                guard seen.insert(name).inserted else { continue }
                var value = c.text
                if c.complex {
                    found.append(OfficeEntry(section: k?.section ?? sectionFor(part), name: name, value: value, editable: false, deletable: true))
                    continue
                }
                if k?.date != nil, let d = DateText.parse(value) { value = DateText.display(d) }
                found.append(OfficeEntry(section: k?.section ?? sectionFor(part), name: name, value: value, editable: true, deletable: true))
            }
            entries += found
        }
        entries = OfficeNames.arrange(entries)

        if let path = paths[.custom], let data = try zip.read(path) {
            for c in PartXML.children(data) where c.local == "property" {
                guard let name = c.attributes["name"], let type = c.firstChild else { continue }
                let editable = Self.editableCustomTypes.contains(type)
                var value = editable ? c.text : (c.text.isEmpty ? "(\(type))" : c.text)
                if type == "filetime", let d = DateText.parse(value) { value = DateText.display(d) }
                entries.append(OfficeEntry(section: OfficeSection.custom, name: name, value: value, editable: editable, deletable: true))
            }
        }
        if let thumb = thumbnailPath(zip), let e = zip.entry(named: thumb) {
            entries.append(OfficeEntry(
                section: OfficeSection.summary, name: "Thumbnail", value: "(Binary data \(e.uncompressedSize) bytes)",
                editable: false, deletable: true))
        }
        return entries
    }

    private static func sectionFor(_ part: Part) -> String { part == .core ? OfficeSection.summary : OfficeSection.document }

    private static let editableCustomTypes: Set<String> = [
        "lpwstr", "lpstr", "i1", "i2", "i4", "i8", "int", "ui1", "ui2", "ui4", "ui8", "uint", "r4", "r8", "bool", "filetime",
    ]

    // MARK: Writing

    static func write(_ bytes: [UInt8], changes: [OfficeChange]) throws -> [UInt8] {
        let zip = try ZipArchive(bytes: bytes)
        var paths = try partPaths(zip)
        var texts: [String: XMLText] = [:]
        var removed = Set<String>()

        func load(_ name: String, fallback: String? = nil) throws -> XMLText {
            if let t = texts[name] { return t }
            guard let data = try zip.read(name) ?? fallback.map({ Array($0.utf8) }) else {
                throw MetadataError.malformed(detail: "Missing \(name)")
            }
            let t = try XMLText(bytes: data)
            texts[name] = t
            return t
        }

        let strict = try isStrict(zip)

        func part(_ p: Part, creating: Bool) throws -> XMLText? {
            if let path = paths[p] { return try load(path) }
            guard creating else { return nil }
            guard zip.entry(named: p.path) == nil else {
                throw MetadataError.unsupportedStructure(detail: "\(p.path) exists but is not linked")
            }
            texts[p.path] = try XMLText(bytes: Array(p.template(strict: strict).utf8))
            paths[p] = p.path
            let rels = try load("_rels/.rels", fallback: relsTemplate)
            try rels.append(
                toRoot: "<Relationship Id=\"\(rels.nextRelationshipID())\" Type=\"\(p.relType(strict: strict))\" Target=\"\(p.path)\"/>")
            try load("[Content_Types].xml").append(
                toRoot: "<Override PartName=\"/\(p.path)\" ContentType=\"\(p.contentType)\"/>")
            return texts[p.path]
        }

        let currentCore = try paths[.core].flatMap { try zip.read($0) }.map(PartXML.children) ?? []
        let currentApp = try paths[.app].flatMap { try zip.read($0) }.map(PartXML.children) ?? []

        for change in changes {
            let name = change.name
            try checkXML(name, name)
            if let value = change.value { try checkXML(value, name) }
            if name == "Thumbnail", change.group != OfficeSection.custom {
                guard change.value == nil, let thumb = thumbnailPath(zip) else { continue }
                removed.insert(thumb)
                try load("_rels/.rels").removeRelationships(typeSuffix: "/metadata/thumbnail")
                try load("[Content_Types].xml").removeOverride(partName: "/" + thumb)
                continue
            }

            let isCustom = change.group == OfficeSection.custom
                || (change.group.isEmpty && resolve(name, core: currentCore, app: currentApp) == nil)
            if isCustom {
                if let value = change.value {
                    guard let custom = try part(.custom, creating: true) else { throw MetadataError.noPlaceToStore(field: name) }
                    try custom.setCustom(name: name, value: value)
                } else if let p = try part(.custom, creating: false) {
                    try p.removeCustom(name: name)
                }
                continue
            }

            guard let target = resolve(name, core: currentCore, app: currentApp) else { continue }
            let existing = (target.part == .core ? currentCore : currentApp).first { canonical($0.ns) == target.ns && $0.local == target.local }
            if change.value != nil, existing?.complex == true {
                throw MetadataError.structuredValue(field: name)
            }
            var text: String?
            if let value = change.value, !value.isEmpty {
                if target.known?.date != nil {
                    guard let d = DateText.parse(value) else { throw MetadataError.invalidDate(field: name) }
                    text = DateText.w3cdtf(d)
                } else {
                    text = value
                }
            }
            guard let xml = try part(target.part, creating: text != nil) else { continue }
            try xml.set(
                ns: target.ns, prefix: target.prefix, local: target.local, value: text,
                xsiDateType: target.known?.date == .w3cdtf)
        }

        var replacements: [String: [UInt8]] = [:]
        for (name, t) in texts where !removed.contains(name) {
            let old = try zip.read(name)
            if old != t.bytes { replacements[name] = t.bytes }
        }
        return try zip.patched(replacements, removing: removed)
    }

    /// XML 1.0 cannot carry most control characters, even escaped; Office refuses such files.
    private static func checkXML(_ s: String, _ name: String) throws {
        for u in s.unicodeScalars where (u.value < 0x20 && u != "\t" && u != "\n" && u != "\r") || u.value == 0xFFFE || u.value == 0xFFFF {
            throw MetadataError.controlCharacter(field: name)
        }
    }

    private static let relsTemplate =
        "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"\(nsRels)\"></Relationships>"

    private struct Target {
        var part: Part
        var ns: String
        var prefix: String
        var local: String
        var known: Known?
    }

    /// Finds where a property lives: a known name, or an element already present in the file.
    private static func resolve(_ name: String, core: [PartXML.Child], app: [PartXML.Child]) -> Target? {
        for part in [Part.core, .app] {
            if let k = known(part).first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                return Target(part: part, ns: k.ns, prefix: k.prefix, local: k.local, known: k)
            }
        }
        for (part, children) in [(Part.core, core), (Part.app, app)] {
            if let c = children.first(where: { $0.local == name }) {
                return Target(part: part, ns: canonical(c.ns), prefix: "", local: c.local, known: nil)
            }
        }
        return nil
    }

    private static func partPaths(_ zip: ZipArchive) throws -> [Part: String] {
        var result: [Part: String] = [:]
        for r in try relationships(zip) {
            guard let type = r["Type"], let target = r["Target"] else { continue }
            let path = target.hasPrefix("/") ? String(target.dropFirst()) : target
            for p in Part.allCases where p.relType(strict: false) == type || p.relType(strict: true) == type { result[p] = path }
        }
        return result.filter { zip.entry(named: $0.value) != nil }
    }

    private static func isStrict(_ zip: ZipArchive) throws -> Bool {
        try relationships(zip).contains { ($0["Type"] ?? "").hasPrefix("http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument") }
    }

    private static func thumbnailPath(_ zip: ZipArchive) -> String? {
        for r in (try? relationships(zip)) ?? [] {
            guard let type = r["Type"], type.hasSuffix("/metadata/thumbnail"), let target = r["Target"] else { continue }
            let path = target.hasPrefix("/") ? String(target.dropFirst()) : target
            if zip.entry(named: path) != nil { return path }
        }
        return nil
    }

    private static func relationships(_ zip: ZipArchive) throws -> [[String: String]] {
        guard let rels = try zip.read("_rels/.rels") else { return [] }
        return PartXML.children(rels).filter { $0.local == "Relationship" }.map(\.attributes)
    }

    static func thumbnailBytes(_ bytes: [UInt8], limit: Int) -> Data? {
        guard let zip = try? ZipArchive(bytes: bytes) else { return nil }
        func fits(_ name: String) -> Bool {
            guard let entry = zip.entry(named: name) else { return false }
            return entry.compressedSize <= limit && entry.uncompressedSize <= limit
        }
        guard fits("_rels/.rels"), let path = thumbnailPath(zip), fits(path),
              let raw = try? zip.read(path), !raw.isEmpty else { return nil }
        return Data(raw)
    }

    /// Supplemental read-only metadata stored outside the three standard `docProps` parts
    /// (`docProps/meta.xml`, `word/settings.xml`, and embedded media inventory).
    static func readExtras(_ bytes: [UInt8]) -> [Field] {
        guard let zip = try? ZipArchive(bytes: bytes) else { return [] }
        let group = "OOXML"
        var out: [Field] = []
        func ro(_ name: String, _ value: String) {
            guard !value.isEmpty else { return }
            out.append(Field(id: FieldID(group: group, name: name), value: value, isEditable: false, isDeletable: false))
        }

        if let meta = try? zip.read("docProps/meta.xml") {
            for c in PartXML.children(meta) where !c.text.isEmpty {
                let name = c.local == "generator" ? "Generator" : c.local.prefix(1).uppercased() + c.local.dropFirst()
                ro(name, c.text)
            }
        }

        if let settings = try? zip.read("word/settings.xml") {
            let parsed = WordSettingsReader.parse(Data(settings))
            if parsed.rsidCount > 0 { ro("EditingSessions", String(parsed.rsidCount)) }
            if let root = parsed.rsidRoot { ro("RootSessionID", root) }
            if parsed.trackRevisions { ro("TrackRevisions", "true") }
            if let prot = parsed.protection { ro("DocumentProtection", prot) }
            if !parsed.languages.isEmpty { ro("ThemeLanguage", parsed.languages.joined(separator: ", ")) }
        }

        let media = zip.entries.filter {
            ($0.name.hasPrefix("word/media/") || $0.name.hasPrefix("ppt/media/") || $0.name.hasPrefix("xl/media/"))
                && !$0.name.hasSuffix("/")
        }
        if !media.isEmpty {
            let totalBytes = media.reduce(Int64(0)) { $0 + Int64($1.uncompressedSize) }
            let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            ro("EmbeddedMedia", "\(media.count) (\(sizeText))")
        }
        return out
    }
}

private final class WordSettingsReader: NSObject, XMLParserDelegate {
    var rsidCount = 0
    var rsidRoot: String?
    var trackRevisions = false
    var protection: String?
    var languages: [String] = []

    static func parse(_ data: Data) -> WordSettingsReader {
        let r = WordSettingsReader()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = true
        p.delegate = r
        p.parse()
        return r
    }

    private func attr(_ dict: [String: String], _ key: String) -> String? {
        dict[key] ?? dict["w:\(key)"] ?? dict.first { $0.key.hasSuffix(":\(key)") }?.value
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "rsid":
            rsidCount += 1
        case "rsidRoot":
            rsidRoot = attr(attributes, "val")
        case "trackRevisions":
            let v = attr(attributes, "val")?.lowercased()
            trackRevisions = (v == nil || v == "1" || v == "true" || v == "on")
        case "documentProtection":
            if let edit = attr(attributes, "edit") {
                let enforced = ["1", "true", "on"].contains(attr(attributes, "enforcement")?.lowercased() ?? "")
                protection = enforced ? "\(edit) (enforced)" : edit
            }
        case "themeFontLang":
            for k in ["val", "eastAsia", "bidi"] {
                if let v = attr(attributes, k), !v.isEmpty, !languages.contains(v) { languages.append(v) }
            }
        default:
            break
        }
    }
}

/// The direct children of a part's root element, with their text.
private final class PartXML: NSObject, XMLParserDelegate {
    struct Child {
        var ns: String
        var local: String
        var attributes: [String: String]
        var text: String
        var firstChild: String?
        var complex: Bool
    }

    private var depth = 0
    private var result: [Child] = []
    private var current: Child?
    private var leaves: [String] = []
    private var buffer = ""

    static func children(_ bytes: [UInt8]) -> [Child] {
        let d = PartXML()
        let p = XMLParser(data: Data(bytes))
        p.shouldProcessNamespaces = true
        p.delegate = d
        p.parse()
        return d.result
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        if depth == 2 {
            current = Child(ns: namespaceURI ?? "", local: name, attributes: attributes, text: "", firstChild: nil, complex: false)
            leaves = []
            buffer = ""
        } else if depth > 2 {
            if current?.firstChild == nil { current?.firstChild = name }
            current?.complex = true
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if depth >= 2 { buffer += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if depth > 2 {
            if !buffer.isEmpty { leaves.append(buffer) }
            buffer = ""
        } else if depth == 2, var c = current {
            c.text = c.complex ? leaves.joined(separator: ", ") : buffer
            result.append(c)
            current = nil
        }
        depth -= 1
    }
}

/// Edits an XML document as text so everything outside the touched elements stays byte-identical.
private final class XMLText {
    private let text: NSMutableString
    private let bom: [UInt8]
    private let encoding: String.Encoding

    init(bytes: [UInt8]) throws {
        var body = bytes
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bom = [0xEF, 0xBB, 0xBF]; encoding = .utf8; body = Array(bytes.dropFirst(3))
        } else if bytes.starts(with: [0xFF, 0xFE]) {
            bom = [0xFF, 0xFE]; encoding = .utf16LittleEndian; body = Array(bytes.dropFirst(2))
        } else if bytes.starts(with: [0xFE, 0xFF]) {
            bom = [0xFE, 0xFF]; encoding = .utf16BigEndian; body = Array(bytes.dropFirst(2))
        } else {
            bom = []; encoding = .utf8
        }
        guard let s = String(data: Data(body), encoding: encoding) else {
            throw MetadataError.unsupportedStructure(detail: "XML encoding")
        }
        if encoding == .utf8,
           let m = try NSRegularExpression(pattern: "^\\s*<\\?xml[^>]*encoding\\s*=\\s*[\"']([^\"']+)[\"']")
               .firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
            let declared = (s as NSString).substring(with: m.range(at: 1))
            if declared.lowercased() != "utf-8" { throw MetadataError.unsupportedStructure(detail: "XML encoding \(declared)") }
        }
        text = NSMutableString(string: s)
    }

    var bytes: [UInt8] { bom + Array((text as String).data(using: encoding) ?? Data()) }

    private func regex(_ pattern: String) throws -> NSRegularExpression {
        try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    }

    private var whole: NSRange { NSRange(location: 0, length: text.length) }

    private func rootTag() throws -> (range: NSRange, name: String, prefix: String) {
        let re = try regex("<(?![?!])(?:([\\w.-]+):)?([\\w.-]+)(?=[\\s/>])[^>]*>")
        guard let m = re.firstMatch(in: text as String, range: whole) else {
            throw MetadataError.malformed(detail: "Malformed XML")
        }
        let prefix = m.range(at: 1).location == NSNotFound ? "" : text.substring(with: m.range(at: 1))
        let name = text.substring(with: m.range(at: 2))
        if text.substring(with: m.range).hasSuffix("/>") { throw MetadataError.unsupportedStructure(detail: "Empty XML root") }
        return (m.range, prefix.isEmpty ? name : "\(prefix):\(name)", prefix)
    }

    /// The prefix bound to `ns` in the root tag ("" for the default namespace), or nil when undeclared.
    private func prefix(for ns: String, in tag: String) -> String? {
        if let strict = strictNamespaces[ns], let p = declaredPrefix(for: strict, in: tag) { return p }
        return declaredPrefix(for: ns, in: tag)
    }

    private func declaredPrefix(for ns: String, in tag: String) -> String? {
        let esc = NSRegularExpression.escapedPattern(for: ns)
        let range = NSRange(location: 0, length: (tag as NSString).length)
        if let m = try? NSRegularExpression(pattern: "xmlns:([\\w.-]+)\\s*=\\s*[\"']\(esc)[\"']").firstMatch(in: tag, range: range) {
            return (tag as NSString).substring(with: m.range(at: 1))
        }
        if (try? NSRegularExpression(pattern: "\\sxmlns\\s*=\\s*[\"']\(esc)[\"']").firstMatch(in: tag, range: range)) != nil {
            return ""
        }
        return nil
    }

    /// An element as it is written.
    private struct Element {
        let range: NSRange
        /// Its name, with the prefix if there is one.
        let tag: String
        let prefix: String
        let attrs: String
        let body: String
    }

    /// The elements called `local` in the root, whatever their prefix.
    private func elements(_ local: String) throws -> [Element] {
        let start = NSMaxRange(try rootTag().range)
        let q = NSRegularExpression.escapedPattern(for: local)
        let re = try regex("<((?:([\\w.-]+):)?\(q))(?=[\\s/>])((?:\\s[^>]*?)?)(?:/>|>(.*?)</\\1\\s*>)")
        return re.matches(in: text as String, range: NSRange(location: start, length: text.length - start)).map { m in
            func group(_ k: Int) -> String { m.range(at: k).location == NSNotFound ? "" : text.substring(with: m.range(at: k)) }
            return Element(range: m.range, tag: group(1), prefix: group(2), attrs: group(3), body: group(4))
        }
    }

    /// The namespace an element is in. Office declares namespaces on the root, but lxml, and so openpyxl, declares them
    /// on the elements that use them.
    private func namespace(of element: Element) throws -> String {
        let name = element.prefix.isEmpty ? "xmlns" : "xmlns:\(NSRegularExpression.escapedPattern(for: element.prefix))"
        let re = try regex("\\s\(name)\\s*=\\s*[\"']([^\"']*)[\"']")
        for tag in [element.attrs, text.substring(with: try rootTag().range)] {
            if let m = re.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) {
                return canonical((tag as NSString).substring(with: m.range(at: 1)))
            }
        }
        return ""
    }

    private func declare(prefix: String, ns: String) throws -> String {
        let root = try rootTag()
        if let found = self.prefix(for: ns, in: text.substring(with: root.range)) { return found }
        text.insert(" xmlns:\(prefix)=\"\(ns)\"", at: root.range.location + root.range.length - 1)
        return prefix
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func insertBeforeRootEnd(_ xml: String) throws {
        let root = try rootTag()
        let r = text.range(of: "</\(root.name)", options: .backwards)
        guard r.location != NSNotFound else { throw MetadataError.malformed(detail: "Malformed XML") }
        text.insert(xml, at: r.location)
    }

    func append(toRoot xml: String) throws { try insertBeforeRootEnd(xml) }

    func set(ns: String, prefix hint: String, local: String, value: String?, xsiDateType: Bool) throws {
        if let e = try elements(local).first(where: { try namespace(of: $0) == ns }) {
            text.replaceCharacters(in: e.range, with: value.map { "<\(e.tag)\(e.attrs)>\(escape($0))</\(e.tag)>" } ?? "")
            return
        }
        guard let value else { return }
        let prefix = try declare(prefix: hint, ns: ns)
        var attributes = ""
        if xsiDateType {
            let xsi = try declare(prefix: "xsi", ns: nsXSI)
            attributes = " \(xsi):type=\"\(prefix):W3CDTF\""
        }
        let qname = prefix.isEmpty ? local : "\(prefix):\(local)"
        try insertBeforeRootEnd("<\(qname)\(attributes)>\(escape(value))</\(qname)>")
    }

    // MARK: Custom properties

    private func propertyElements() throws -> [(name: String, element: Element)] {
        let nameRe = try regex("\\sname\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')")
        return try elements("property").map { e in
            let attrs = e.attrs as NSString
            guard let n = nameRe.firstMatch(in: e.attrs, range: NSRange(location: 0, length: attrs.length)) else { return ("", e) }
            let r = n.range(at: 1).location != NSNotFound ? n.range(at: 1) : n.range(at: 2)
            return (unescape(attrs.substring(with: r)), e)
        }
    }

    func setCustom(name: String, value: String) throws {
        let props = try propertyElements()
        let vtRe = try regex("^(\\s*<(?:[\\w.-]+:)?(\\w+)[^>]*>)(.*?)(</(?:[\\w.-]+:)?\\2\\s*>\\s*)$")

        if let p = props.first(where: { $0.name == name })?.element {
            let nsBody = p.body as NSString
            guard let m = vtRe.firstMatch(in: p.body, range: NSRange(location: 0, length: nsBody.length)) else {
                throw MetadataError.notEditable(field: name)
            }
            let type = nsBody.substring(with: m.range(at: 2))
            let old = nsBody.substring(with: m.range(at: 3))
            let new = try customText(value, type: type, old: old, name: name)
            let body = nsBody.replacingCharacters(in: m.range(at: 3), with: new)
            text.replaceCharacters(in: p.range, with: "<\(p.tag)\(p.attrs)>\(body)</\(p.tag)>")
            return
        }

        let vt = try declare(prefix: "vt", ns: nsVT)
        let vtq = vt.isEmpty ? "" : "\(vt):"
        let pid = (props.compactMap { p -> Int? in
            let attrs = p.element.attrs as NSString
            guard let r = try? NSRegularExpression(pattern: "\\spid\\s*=\\s*[\"'](\\d+)[\"']").firstMatch(in: p.element.attrs, range: NSRange(location: 0, length: attrs.length)) else { return nil }
            return Int(attrs.substring(with: r.range(at: 1)))
        }.max() ?? 1) + 1
        let attrName = escape(name).replacingOccurrences(of: "\"", with: "&quot;")
        let prefix = self.prefix(for: nsCustom, in: text.substring(with: try rootTag().range)) ?? ""
        let qn = prefix.isEmpty ? "property" : "\(prefix):property"
        try insertBeforeRootEnd(
            "<\(qn) fmtid=\"\(userFmtid)\" pid=\"\(pid)\" name=\"\(attrName)\"><\(vtq)lpwstr>\(escape(value))</\(vtq)lpwstr></\(qn)>")
    }

    func removeCustom(name: String) throws {
        if let p = try propertyElements().first(where: { $0.name == name }) { text.deleteCharacters(in: p.element.range) }
    }

    private func customText(_ value: String, type: String, old: String, name: String) throws -> String {
        let bad = MetadataError.invalidValue(field: name)
        let v = value.trimmingCharacters(in: .whitespaces)
        switch type {
        case "lpwstr", "lpstr": return escape(value)
        case "i1", "i2", "i4", "i8", "int", "ui1", "ui2", "ui4", "ui8", "uint":
            guard Int64(v) != nil else { throw bad }
            return v
        case "r4", "r8": guard Double(v) != nil else { throw bad }; return v
        case "bool":
            let on = ["true", "yes", "1"].contains(v.lowercased()), off = ["false", "no", "0"].contains(v.lowercased())
            guard on || off else { throw bad }
            return old == "0" || old == "1" ? (on ? "1" : "0") : (on ? "true" : "false")
        case "filetime":
            guard let d = DateText.parse(v) else { throw bad }
            return DateText.w3cdtf(d)
        default: throw MetadataError.notEditable(field: name)
        }
    }

    /// The next free "rIdN", as Office itself numbers relationships.
    func nextRelationshipID() throws -> String {
        let re = try regex("\\bId\\s*=\\s*[\"']rId(\\d+)[\"']")
        let used = re.matches(in: text as String, range: whole).compactMap { Int(text.substring(with: $0.range(at: 1))) }
        let last = used.max() ?? 0
        guard last < Int.max else { throw MetadataError.tooLarge(detail: "Word relationship identifier") }
        return "rId\(last + 1)"
    }

    func removeOverride(partName: String) throws {
        let p = NSRegularExpression.escapedPattern(for: partName)
        let re = try regex("<(?:[\\w.-]+:)?Override\\b[^>]*\\bPartName\\s*=\\s*[\"']\(p)[\"'][^>]*/>")
        for m in re.matches(in: text as String, range: whole).reversed() { text.deleteCharacters(in: m.range) }
    }

    func removeRelationships(typeSuffix: String) throws {
        let re = try regex("<(?:[\\w.-]+:)?Relationship\\b[^>]*\\bType\\s*=\\s*[\"'][^\"']*\(NSRegularExpression.escapedPattern(for: typeSuffix))[\"'][^>]*/>")
        for m in re.matches(in: text as String, range: whole).reversed() { text.deleteCharacters(in: m.range) }
    }
}
