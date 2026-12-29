import Foundation

/// An XML part of an Office file. It is read to learn what it says, and changed only by cutting byte ranges out of
/// it, so everything that stays is byte for byte what it was.
///
/// `XMLDocument` can't do this: it drops text made only of spaces, loses line breaks in attributes, and writes the
/// whole part anew, including paragraphs nobody changed.
///
/// `XMLParser` refuses an attribute value of more than 10 MB, and so a part that has one can't be read here.
struct XMLPart {
    struct Element {
        /// Its name without the prefix.
        let name: String
        let namespace: String
        /// By name as written, such as "w:id".
        let attributes: [String: String]
        /// Where the element around it is in `elements`; nil for the root.
        let parent: Int?
    }

    enum Cut {
        /// The element with everything in it.
        case element
        /// Only its tags; what is between them stays.
        case tags
    }

    /// In the order they open, the root first.
    let elements: [Element]
    private let bytes: [UInt8]
    private let markup: Layout
    private let encoding: String.Encoding?

    fileprivate static let invalid = MetadataError.malformed(detail: "Invalid XML")

    init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        encoding = Self.wideEncoding(of: bytes)
        if let encoding {
            guard let text = String(bytes: bytes, encoding: encoding) else { throw Self.invalid }
            markup = try Layout(markup: Array(text.utf8))
        } else {
            markup = try Layout(markup: bytes)
        }
        elements = try Self.read(bytes, with: ElementReader()).elements
        guard elements.count == markup.tags.count else { throw Self.invalid }
    }

    private static func read<Reader: XMLParserDelegate>(_ bytes: [UInt8], with reader: Reader) throws -> Reader {
        let parser = XMLParser(data: Data(bytes))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.delegate = reader
        guard parser.parse() else { throw invalid }
        return reader
    }

    /// Office files are in UTF-8 or UTF-16. UTF-16 is cut as UTF-8 and turned back, because its "<" isn't one byte.
    private static func wideEncoding(of bytes: [UInt8]) -> String.Encoding? {
        switch (bytes.first, bytes.dropFirst().first) {
        case (0xFF, 0xFE), (0x3C, 0x00): .utf16LittleEndian
        case (0xFE, 0xFF), (0x00, 0x3C): .utf16BigEndian
        default: nil
        }
    }

    /// The part without what `choose` picks, or nil when it picks nothing. It is asked about every element, except
    /// those inside one that goes.
    ///
    /// The result is read again, and has to say what the part said before, without what was cut. It doesn't when text
    /// that stays needs something from a tag that went.
    func cutting(_ choose: (Element) throws -> Cut?) throws -> [UInt8]? {
        var cuts: [(element: Int, cut: Cut)] = []
        var position = 0
        for (index, element) in elements.enumerated() where markup.tags[index].opening.lowerBound >= position {
            guard let cut = try choose(element) else { continue }
            cuts.append((index, cut))
            if cut == .element { position = markup.tags[index].closing.upperBound }
        }
        guard !cuts.isEmpty else { return nil }
        var result = markup.without(cuts)
        if let encoding { result = Array(String(decoding: result, as: UTF8.self).data(using: encoding) ?? Data()) }
        let expected = try Self.read(bytes, with: ContentReader()).content.without(cuts)
        let saved = try? Self.read(result, with: ContentReader()).content.bytes
        guard saved == expected else { throw MetadataError.historyWouldChangeContent }
        return result
    }
}

// MARK: - Where the tags are

extension XMLPart {
    /// Bytes, and where in them each element's tags are, in the order the elements open.
    fileprivate struct Layout {
        private(set) var bytes: [UInt8] = []
        private(set) var tags: [(opening: Range<Int>, closing: Range<Int>)] = []

        mutating func append(_ text: String) { bytes += text.utf8 }

        mutating func open(_ tag: String) {
            let start = bytes.count
            append(tag)
            tags.append((start..<bytes.count, bytes.count..<bytes.count))
        }

        mutating func close(_ element: Int, _ tag: String) {
            let start = bytes.count
            append(tag)
            tags[element].closing = start..<bytes.count
        }

        func without(_ cuts: [(element: Int, cut: Cut)]) -> [UInt8] {
            let gone = cuts.flatMap { element, cut in
                let (opening, closing) = tags[element]
                return cut == .tags ? [opening, closing] : [opening.lowerBound..<closing.upperBound]
            }
            return Array(bytes.removingSubranges(RangeSet(gone)))
        }
    }
}

extension XMLPart.Layout {
    /// What "<" can start besides a tag. A document type isn't among them: Office files never have one, and the
    /// entities it declares can stand for any text.
    private static let asides: [(start: [UInt8], end: [UInt8])] = [("<!--", "-->"), ("<![CDATA[", "]]>"), ("<?", "?>")]
        .map { (Array($0.utf8), Array($1.utf8)) }

    /// Far more than any document needs. Reading the content takes longer and more memory with every level.
    private static let maximumDepth = 256

    /// Finds the tags in XML. Whether it is well formed is left to `XMLParser`.
    init(markup: [UInt8]) throws {
        bytes = markup
        var open: [Int] = []
        var rest = markup[...]
        while let start = rest.firstIndex(of: UInt8(ascii: "<")) {
            rest = rest[start...]
            if let aside = Self.asides.first(where: { rest.starts(with: $0.start) }) {
                guard let end = rest.dropFirst(aside.start.count).firstRange(of: aside.end) else { throw XMLPart.invalid }
                rest = markup[end.upperBound...]
                continue
            }
            guard !rest.starts(with: "<!".utf8), let end = Self.endOfTag(rest) else { throw XMLPart.invalid }
            if rest.starts(with: "</".utf8) {
                guard let element = open.popLast() else { throw XMLPart.invalid }
                tags[element].closing = start..<end
            } else {
                guard open.count < Self.maximumDepth else { throw MetadataError.tooLarge(detail: "XML nesting") }
                if markup[end - 2] != UInt8(ascii: "/") { open.append(tags.count) }
                tags.append((start..<end, end..<end))
            }
            rest = markup[end...]
        }
    }

    /// Past the ">" that ends the tag; one inside a quoted value doesn't.
    private static func endOfTag(_ tag: ArraySlice<UInt8>) -> Int? {
        var quote: UInt8?
        for (index, byte) in zip(tag.indices, tag) {
            if let open = quote {
                if byte == open { quote = nil }
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
            } else if byte == UInt8(ascii: ">") {
                return index + 1
            }
        }
        return nil
    }
}

// MARK: - What it says

private final class ElementReader: NSObject, XMLParserDelegate {
    private(set) var elements: [XMLPart.Element] = []
    private var open: [Int] = []

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        let namespace = namespaceURI ?? ""
        // The parser lets a prefix that was never declared pass, and then the element could be anything.
        if namespace.isEmpty, qualifiedName?.contains(":") == true { return parser.abortParsing() }
        elements.append(XMLPart.Element(name: name, namespace: namespace, attributes: attributes, parent: open.last))
        open.append(elements.count - 1)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        _ = open.popLast()
    }
}

/// Writes down everything a part says in one form: two parts give the same bytes only when their elements, attributes
/// and text are the same.
private final class ContentReader: NSObject, XMLParserDelegate {
    private(set) var content = XMLPart.Layout()
    /// The elements around the current place, each with the "xmlns:…" and "xml:…" attributes that hold inside it. What
    /// the root declares is left out, because it holds everywhere.
    private var open: [(element: Int, context: [String: String])] = []
    /// What the next tag declares, and what the root's did.
    private var declared: [String: String] = [:]
    private var rootDeclared: [String: String] = [:]

    private static let inherited = ["xml:space", "xml:lang", "xml:base"]
    private static let separators = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-.")).inverted

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespace: String) {
        declared["xmlns:\(prefix)"] = namespace
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        if open.isEmpty { rootDeclared = declared }
        var context = open.last?.context ?? [:]
        for (prefix, namespace) in declared { context[prefix] = rootDeclared[prefix] == namespace ? nil : namespace }
        for name in Self.inherited { if let value = attributes[name] { context[name] = value } }
        declared = [:]
        open.append((content.tags.count, context))
        content.open(Self.tag(name, namespaceURI ?? "", attributes, in: context))
    }

    /// The tag as it would be if the element stood alone, with everything it takes from the elements around it. The
    /// control characters between the pieces can't occur in XML, so no text looks like a tag.
    private static func tag(_ name: String, _ namespace: String, _ attributes: [String: String], in context: [String: String]) -> String {
        var all = attributes
        if !context.isEmpty {
            // Values can hold prefixes too, such as "wps" in Requires="wps".
            let words = Set(attributes.flatMap { "\($0) \($1)".components(separatedBy: separators) })
            for key in words.map({ "xmlns:\($0)" }) + inherited where all[key] == nil { all[key] = context[key] }
        }
        let pieces = [namespace, name] + all.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
        return "\u{1}\(pieces.joined(separator: "\u{2}"))\u{3}"
    }

    func parser(_ parser: XMLParser, foundCharacters text: String) { content.append(text) }

    func parser(_ parser: XMLParser, foundCDATA block: Data) { content.append(String(decoding: block, as: UTF8.self)) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if let (element, _) = open.popLast() { content.close(element, "\u{4}") }
    }
}
