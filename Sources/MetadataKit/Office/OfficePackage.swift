import Foundation

/// The parts of a workbook or presentation, what each is listed as, and how they link to each other.
struct OfficePackage {
    struct Link: Hashable {
        let id: String
        let type: String
        /// The part it leads to, as the archive spells it; nil for a web address and for a part that isn't there.
        let target: String?
    }

    /// Stands for the file itself, whose links lead to the workbook or presentation and its properties.
    static let root = ""

    let zip: ZipArchive
    /// By the part they are in.
    let links: [String: [Link]]
    /// The workbook or presentation.
    let main: String
    /// The entry that says what each part is.
    let listing: String
    /// Every part under the name links use for it.
    private let names: [String: String]
    private let listed: [String: String]
    private let listedByExtension: [String: String]

    init(_ zip: ZipArchive) throws {
        let entries = zip.entries.map(\.name).filter { !$0.hasSuffix("/") }
        let names = try Dictionary(entries.map { (Self.key($0), $0) }) { (_, _) throws -> String in
            throw MetadataError.malformed(detail: "Two Office parts with one name")
        }
        let links = try Self.links(in: zip, names: names)
        guard let main = links[Self.root]?.first(where: { $0.type.hasSuffix("/officeDocument") })?.target,
              let listing = names[Self.key("[Content_Types].xml")], let list = try zip.read(listing).map(OfficeElement.parse) else {
            throw MetadataError.malformed(detail: "Missing Office document")
        }
        func types(_ element: String, _ attribute: String) -> [String: String] {
            Dictionary(list.children.filter { $0.name == element }.compactMap { entry in
                entry.attributes[attribute].map { (Self.key($0), entry.attributes["ContentType"] ?? "") }
            }) { first, _ in first }
        }
        self.zip = zip
        self.names = names
        self.links = links
        self.main = main
        self.listing = listing
        listed = types("Override", "PartName")
        listedByExtension = types("Default", "Extension")
    }

    /// Everything in the archive but folders, links and the list of types.
    var parts: [String] { names.values.filter { !$0.lowercased().hasSuffix(".rels") && $0 != listing }.sorted() }

    /// Whether changing what is in the file would break a signature.
    var isSigned: Bool {
        links.values.joined().contains {
            $0.target != nil && $0.type == "http://schemas.openxmlformats.org/package/2006/relationships/digital-signature/signature"
        }
    }

    /// Whole files in this one: the workbook behind a chart, a document someone inserted.
    var embeddedFiles: [String] {
        let linked = Set(links.values.joined().filter { $0.type.hasSuffix("/package") || $0.type.hasSuffix("/oleObject") }.compactMap(\.target))
        return parts.filter { linked.contains($0) || $0.lowercased().contains("/embeddings/") }
    }

    /// What the file says the part is.
    func type(of part: String) -> String? {
        listed[Self.key(part)] ?? listedByExtension[(part as NSString).pathExtension.lowercased()]
    }

    func read(_ part: String) throws -> OfficeElement { try OfficeElement.parse(bytes(part)) }

    func bytes(_ part: String) throws -> [UInt8] { try bytes(part, limit: ZipArchive.maxEntrySize) }

    /// A sheet can be far larger than any other part. This is only for looking through it, not for reading it as elements.
    func sheetBytes(_ part: String) throws -> [UInt8] { try bytes(part, limit: ZipArchive.maxXMLSize) }

    private func bytes(_ part: String, limit: Int) throws -> [UInt8] {
        guard let bytes = try zip.read(part, limit: limit) else { throw MetadataError.malformed(detail: "Missing Office part") }
        return bytes
    }

    /// The archive's entry with the links of `part`, if it has any.
    func linksEntry(of part: String) -> String? {
        let pieces = Self.key(part).split(separator: "/")
        return names[(pieces.dropLast() + ["_rels", (pieces.last ?? "") + ".rels"]).joined(separator: "/")]
    }

    /// The part a name in the list of types stands for.
    func part(listedAs name: String) -> String? { names[Self.key(name)] }

    /// The parts that can be reached from the given ones by following `links`.
    static func reachable(from start: [String], by links: [String: [Link]]) -> Set<String> {
        var seen: Set<String> = []
        var queue = start
        while let part = queue.popLast() {
            for case let target? in (links[part] ?? []).map(\.target) where seen.insert(target).inserted { queue.append(target) }
        }
        return seen
    }

    // MARK: Names

    /// Part names are compared without case, and may be written with escapes and a slash in front.
    private static func key(_ name: String) -> String {
        String((name.removingPercentEncoding ?? name).lowercased().drop { $0 == "/" })
    }

    private static func links(in zip: ZipArchive, names: [String: String]) throws -> [String: [Link]] {
        var links: [String: [Link]] = [:]
        for (key, entry) in names where key.hasSuffix(".rels") {
            try Task.checkCancellation()
            let pieces = key.split(separator: "/")
            guard pieces.count > 1, pieces[pieces.count - 2] == "_rels", let file = pieces.last, let bytes = try zip.read(entry) else { continue }
            let folder = Array(pieces.dropLast(2))
            let source = (folder + [file.dropLast(".rels".count)]).joined(separator: "/")
            links[names[source] ?? source] = try OfficeElement.parse(bytes).children.filter { $0.name == "Relationship" }.map { link in
                let target = link.attributes["TargetMode"] == "External" ? nil : link.attributes["Target"].map { path($0, from: folder) }
                return Link(id: link.attributes["Id"] ?? "", type: link.attributes["Type"] ?? "", target: target.flatMap { names[$0] })
            }
        }
        return links
    }

    private static func path(_ target: String, from folder: [Substring]) -> String {
        let isAbsolute = target.hasPrefix("/")
        return key(target).split(separator: "/").reduce(into: isAbsolute ? [] : folder) { path, piece in
            if piece == ".." { _ = path.popLast() } else if piece != "." { path.append(piece) }
        }.joined(separator: "/")
    }
}
