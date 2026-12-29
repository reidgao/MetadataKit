import Foundation

/// How many rows and columns of a sheet aren't shown, though something is in them. A sheet can have millions of cells,
/// so they are counted while they go by, and only if any of them can be hidden.
struct OfficeHiddenCells {
    let rows: Int
    let columns: Int

    init(in sheet: [UInt8]) throws {
        let data = Data(sheet)
        // Only UTF-16, the other encoding the format allows, has zeros. A search finds nothing there.
        let reader = OfficeHiddenCellsReader(mayHideRows: sheet.contains(0) || Self.mayHideRows(data))
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse() || reader.hidesNothing else { throw MetadataError.malformed(detail: "Invalid Office XML") }
        rows = reader.rows
        columns = reader.columns
    }

    /// Looking at how each row begins takes milliseconds where reading every cell takes seconds. Many programs write for
    /// every row that it isn't hidden, or how high it is. Whatever is written in another way, such as with a prefix, is
    /// worth a closer look.
    private static func mayHideRows(_ sheet: Data) -> Bool {
        guard sheet.range(of: Data(":row".utf8)) == nil else { return true }
        let row = Data("<row".utf8)
        var start = sheet.startIndex
        while let found = sheet.range(of: row, in: start..<sheet.endIndex) {
            let end = sheet[found.upperBound...].firstIndex(of: UInt8(ascii: ">")) ?? sheet.endIndex
            if mayHide(sheet[found.upperBound..<end]) { return true }
            start = end
        }
        return false
    }

    /// A row's start tag, up to the first ">". That one can also be part of a value.
    private static func mayHide(_ tag: Data) -> Bool {
        let endsInValue = tag.withUnsafeBytes { bytes in
            bytes.contains(UInt8(ascii: "'")) || bytes.count { $0 == quote } % 2 == 1
        }
        return endsInValue || !allValues(of: hidden, in: tag, are: isNo) || !allValues(of: height, in: tag, are: isVisible)
    }

    private static let quote = UInt8(ascii: "\"")
    private static let hidden = Data("hidden".utf8)
    /// Of "ht" and "customHeight".
    private static let height = Data("ht".utf8)
    private static let yes = Data("true".utf8)
    private static let no = (word: Data("false".utf8), digit: Data("0".utf8))

    private static func isNo(_ value: Data) -> Bool { value == no.word || value == no.digit }

    /// Whether the height is a plain number from 1. The other attribute only says whether someone chose it.
    private static func isVisible(_ height: Data) -> Bool {
        guard let first = height.first else { return false }
        if height == yes || height == no.word { return true }
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        return first != digits.lowerBound && first != UInt8(ascii: ".") && height.allSatisfy { digits.contains($0) || $0 == UInt8(ascii: ".") }
    }

    /// Whether every attribute whose name ends like this is written as name="value" and has such a value. A tag can be
    /// made of millions of them, so this stops at the first that doesn't.
    private static func allValues(of name: Data, in tag: Data, are isExpected: (Data) -> Bool) -> Bool {
        var start = tag.startIndex
        while let found = tag.range(of: name, in: start..<tag.endIndex) {
            let rest = tag[found.upperBound...]
            guard rest.starts(with: [UInt8(ascii: "="), quote]), isExpected(rest.dropFirst(2).prefix { $0 != quote }) else { return false }
            start = found.upperBound
        }
        return true
    }
}

private final class OfficeHiddenCellsReader: NSObject, XMLParserDelegate {
    /// Excel shows nothing of a row or column that is less than a pixel, whether or not it is marked as hidden. Rows are
    /// measured in points, columns in characters.
    private static let pixelHeight = 0.75
    private static let pixelWidth = 0.09
    /// The last column is XFD.
    private static let maxColumns = 16_384
    private static let maxLetters = 3

    private let mayHideRows: Bool
    /// Whether that was clear before the first row, so the rest wasn't read.
    private(set) var hidesNothing = false

    /// Rows seen so far that are hidden and hold something.
    private(set) var rows = 0
    private var usedColumns: Set<Int> = []
    private var listedColumns: [(numbers: ClosedRange<Int>, isHidden: Bool)] = []
    /// Whether the columns that aren't listed are hidden.
    private var hidesOtherColumns = false

    private var isRowHidden = false
    private var isRowUsed = false
    private var isInCell = false
    private var isInValue = false
    private var column = 0

    init(mayHideRows: Bool) { self.mayHideRows = mayHideRows }

    var columns: Int {
        usedColumns.count { column in listedColumns.first { $0.numbers.contains(column) }?.isHidden ?? hidesOtherColumns }
    }

    /// Office declares no entities, and expanding them is how a small file takes up all memory.
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { parser.abortParsing() }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        switch name {
        case "sheetFormatPr":
            hidesOtherColumns = attributes["defaultColWidth"].flatMap(Double.init).map { $0 < Self.pixelWidth } ?? false
        case "col":
            guard listedColumns.count < Self.maxColumns else { return parser.abortParsing() }
            guard let first = attributes["min"].flatMap(Int.init), let last = attributes["max"].flatMap(Int.init), first <= last else { return }
            let width = attributes["width"].flatMap(Double.init) ?? 0
            listedColumns.append((first...last, attributes.isOn("hidden") || width < Self.pixelWidth))
        case "sheetData":
            hidesNothing = !mayHideRows && !hidesOtherColumns && !listedColumns.contains(where: \.isHidden)
            if hidesNothing { parser.abortParsing() }
        case "row":
            let height = attributes.isOn("customHeight") ? attributes["ht"].flatMap(Double.init) : nil
            isRowHidden = attributes.isOn("hidden") || height.map { $0 < Self.pixelHeight } == true
            isRowUsed = false
            column = 0
        case "c":
            column = attributes["r"].flatMap(Self.column) ?? column + 1
            // A row can be made of millions of cells. Only so many can be in a sheet.
            guard column <= Self.maxColumns else { return parser.abortParsing() }
            isInCell = true
        case "f":
            useCell()
        case "v", "t":
            isInValue = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { if isInValue { useCell() } }
    func parser(_ parser: XMLParser, foundCDATA block: Data) { if isInValue, !block.isEmpty { useCell() } }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v", "t": isInValue = false
        case "c": isInCell = false
        case "row":
            if isRowHidden, isRowUsed { rows += 1 }
            isRowUsed = false
        default: break
        }
    }

    private func useCell() {
        guard isInCell else { return }
        isRowUsed = true
        usedColumns.insert(column)
    }

    /// The number of the column in a cell's address, such as 28 for "AB7".
    private static func column(_ address: String) -> Int? {
        let letters = address.utf8.prefix { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) }
        guard (1...maxLetters).contains(letters.count) else { return nil }
        return letters.reduce(0) { $0 * 26 + Int($1 - UInt8(ascii: "A")) + 1 }
    }
}
