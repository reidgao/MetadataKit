import Foundation

/// An element of an Office part, read with every space kept.
///
/// `XMLDocument` can't be used for these files: it drops text that is only spaces, which Office puts in runs of
/// their own, and doesn't always write back what it read. So parts are only read here, and `cutting` takes
/// elements out of the original bytes.
struct OfficeElement: Equatable {
    /// Its name as written, and without the prefix.
    let tag: String
    let name: String
    let namespace: String
    /// By name as written, such as "authorId" or "r:id".
    let attributes: [String: String]
    /// The links it uses, by their ID in the part's relationships.
    let references: [String]
    fileprivate(set) var children: [OfficeElement] = []
    /// The text directly inside it.
    fileprivate(set) var text = ""

    func child(_ name: String) -> OfficeElement? { children.first { $0.name == name } }

    /// The element and everything in it, in the order they open.
    var all: [OfficeElement] { [self] + children.flatMap(\.all) }

    /// The text of each paragraph in it.
    var paragraphs: [String] {
        if Self.repeated.contains(name) { return [] }
        return name == "p" ? [runs] : children.flatMap(\.paragraphs)
    }

    /// The text of its runs, one after another.
    var runs: String {
        switch name {
        case "t": text
        case "br": "\n"
        case let name where Self.repeated.contains(name): ""
        default: children.map(\.runs).joined()
        }
    }

    /// These say again what is there already: for versions that don't know the first form, and how to pronounce it.
    private static let repeated: Set<String> = ["Fallback", "rPh"]

    private func pruned(_ isRemoved: (OfficeElement) -> Bool) -> OfficeElement {
        var copy = self
        copy.children = children.filter { !isRemoved($0) }.map { $0.pruned(isRemoved) }
        return copy
    }
}

extension [String: String] {
    /// Whether the attribute is there and says yes.
    func isOn(_ attribute: String) -> Bool { ["1", "true"].contains(self[attribute]) }
}

// MARK: - Reading

extension OfficeElement {
    static func parse(_ bytes: [UInt8]) throws -> OfficeElement { try OfficeElementReader.read(bytes, rootOnly: false) }

    /// The part's first element on its own, without reading the rest.
    static func root(of bytes: [UInt8]) throws -> OfficeElement { try OfficeElementReader.read(bytes, rootOnly: true) }

    /// Whether one of `texts` may be in the part, so that it needs a closer look. UTF-16, the other encoding the format
    /// allows, can't be searched like this. Only it has zeros, so they count as a yes.
    static func mayContain(_ texts: [String], in bytes: [UInt8]) -> Bool {
        let data = Data(bytes)
        return bytes.contains(0) || texts.contains { data.range(of: Data($0.utf8)) != nil }
    }
}

private final class OfficeElementReader: NSObject, XMLParserDelegate {
    private static let maxDepth = 256
    private static let linkNamespaces: Set<String> = [
        "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
        "http://purl.oclc.org/ooxml/officeDocument/relationships",
    ]
    /// The older drawings behind comments name their pictures with `o:relid`.
    private static let drawingNamespace = "urn:schemas-microsoft-com:office:office"

    private let rootOnly: Bool
    private var open: [OfficeElement] = []
    private var root: OfficeElement?
    private var prefixes: [String: [String]] = [:]

    private init(rootOnly: Bool) { self.rootOnly = rootOnly }

    static func read(_ bytes: [UInt8], rootOnly: Bool) throws -> OfficeElement {
        let reader = OfficeElementReader(rootOnly: rootOnly)
        let parser = XMLParser(data: Data(bytes))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = reader
        let isComplete = parser.parse()
        guard let root = reader.root, isComplete || rootOnly else { throw MetadataError.malformed(detail: "Invalid Office XML") }
        return root
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI uri: String) {
        prefixes[prefix, default: []].append(uri)
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) { _ = prefixes[prefix]?.popLast() }

    /// Office declares no entities, and expanding them is how a small file takes up all memory.
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { parser.abortParsing() }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        guard open.count < Self.maxDepth else { return parser.abortParsing() }
        let element = OfficeElement(tag: qualifiedName ?? name, name: name, namespace: namespaceURI ?? "", attributes: attributes,
                                    references: attributes.filter { isReference($0.key) }.map(\.value).sorted())
        if rootOnly {
            root = element
            return parser.abortParsing()
        }
        open.append(element)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !open.isEmpty { open[open.count - 1].text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        if !open.isEmpty { open[open.count - 1].text += String(decoding: block, as: UTF8.self) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let element = open.popLast() else { return }
        if open.isEmpty { root = element } else { open[open.count - 1].children.append(element) }
    }

    private func isReference(_ attribute: String) -> Bool {
        let pieces = attribute.split(separator: ":", maxSplits: 1)
        guard pieces.count == 2, let prefix = pieces.first, let name = pieces.last,
              let namespace = prefixes[String(prefix)]?.last else { return false }
        return Self.linkNamespaces.contains(namespace) || (namespace == Self.drawingNamespace && name == "relid")
    }
}

// MARK: - Cutting

extension OfficeElement {
    /// The part without the elements `isRemoved` picks. Every other byte stays as it was, or nothing is returned.
    static func cutting(_ bytes: [UInt8], where isRemoved: (OfficeElement) -> Bool) throws -> [UInt8] {
        let root = try parse(bytes)
        let elements = root.all
        guard elements.contains(where: isRemoved) else { return bytes }
        let spans = try TagScanner.spans(in: bytes)
        guard spans.map(\.tag) == elements.map(\.tag) else { throw MetadataError.unsupportedStructure(detail: "Office XML") }
        var kept: [UInt8] = []
        var position = 0
        for (element, span) in zip(elements, spans) where span.range.lowerBound >= position && isRemoved(element) {
            kept += bytes[position..<span.range.lowerBound]
            position = span.range.upperBound
        }
        kept += bytes[position...]
        guard try parse(kept) == root.pruned(isRemoved) else { throw MetadataError.unsupportedStructure(detail: "Office XML") }
        return kept
    }
}

/// Finds where each element of a well-formed part starts and ends, in the order they open.
private enum TagScanner {
    struct Span {
        let tag: String
        var range: Range<Int>
    }

    static func spans(in bytes: [UInt8]) throws -> [Span] {
        var spans: [Span] = []
        var open: [Int] = []
        var position = 0
        while let start = bytes[position...].firstIndex(of: UInt8(ascii: "<")) {
            let rest = bytes[start...]
            if rest.starts(with: "<!--".utf8) {
                position = try end(of: "-->", in: bytes, from: start + 4)
            } else if rest.starts(with: "<![CDATA[".utf8) {
                position = try end(of: "]]>", in: bytes, from: start + 9)
            } else if rest.starts(with: "<?".utf8) {
                position = try end(of: "?>", in: bytes, from: start + 2)
            } else if rest.starts(with: "</".utf8) {
                position = try end(of: ">", in: bytes, from: start + 2)
                guard let last = open.popLast() else { throw unsupported }
                spans[last].range = spans[last].range.lowerBound..<position
            } else {
                position = try tagEnd(in: bytes, from: start + 1)
                let name = bytes[(start + 1)..<position].prefix { !" \t\r\n/>".utf8.contains($0) }
                spans.append(Span(tag: String(decoding: name, as: UTF8.self), range: start..<position))
                if bytes[position - 2] != UInt8(ascii: "/") { open.append(spans.count - 1) }
            }
        }
        guard open.isEmpty else { throw unsupported }
        return spans
    }

    /// The part could be read, so it isn't damaged, only written in a way that can't be followed here, such as UTF-16.
    private static let unsupported = MetadataError.unsupportedStructure(detail: "Office XML")

    private static func end(of marker: String, in bytes: [UInt8], from start: Int) throws -> Int {
        let marker = Array(marker.utf8)
        var index = start
        while index + marker.count <= bytes.count {
            if bytes[index..<(index + marker.count)].elementsEqual(marker) { return index + marker.count }
            index += 1
        }
        throw unsupported
    }

    /// Past the ">" that closes the tag; one inside a quoted value doesn't.
    private static func tagEnd(in bytes: [UInt8], from start: Int) throws -> Int {
        var quote: UInt8?
        for index in start..<bytes.count {
            let byte = bytes[index]
            if let open = quote {
                if byte == open { quote = nil }
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
            } else if byte == UInt8(ascii: ">") {
                return index + 1
            }
        }
        throw unsupported
    }
}
