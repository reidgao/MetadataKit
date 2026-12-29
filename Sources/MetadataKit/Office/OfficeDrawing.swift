import Foundation

/// An older kind of drawing. Excel keeps the box of each comment in one, next to the sheet's buttons.
struct OfficeDrawing {
    /// A comment as it is drawn. Excel leaves the text to the comment itself; other programs may write it here too.
    struct Box {
        /// Such as "B5", or empty when the drawing names no cell.
        let cell: String
        let text: String?
    }

    private let bytes: [UInt8]
    /// Nil when it mentions comments but can't be read.
    let root: OfficeElement?

    private init(_ bytes: [UInt8]) {
        if let root = try? OfficeElement.parse(bytes) {
            (self.bytes, self.root) = (bytes, root)
            return
        }
        // Excel leaves line breaks in a button's text unclosed, which makes the drawing invalid XML.
        let text = String(bytes: bytes, encoding: .utf8) ?? ""
        self.bytes = Array(text.replacingOccurrences(of: "<br>", with: "<br/>", options: .caseInsensitive).utf8)
        root = try? OfficeElement.parse(self.bytes)
    }

    /// The drawings that have boxes of comments, or may have some.
    static func find(in package: OfficePackage) throws -> [String: OfficeDrawing] {
        let linked = package.links.values.joined().filter { $0.type.hasSuffix("/vmlDrawing") }.compactMap(\.target)
        // Some programs drop the link, or what the file says about the part, but leave the part itself.
        let others = package.parts.filter {
            package.type(of: $0)?.hasSuffix(".vmlDrawing") == true || ($0 as NSString).pathExtension.lowercased() == "vml"
        }
        return try Set(linked + others).reduce(into: [:]) { found, part in
            try Task.checkCancellation()
            let bytes = try package.bytes(part)
            guard OfficeElement.mayContain(["\"Note\"", "'Note'"], in: bytes) else { return }
            let drawing = Self(bytes)
            // Nobody can say that one that can't be read has no boxes.
            if drawing.root.map({ $0.all.contains(where: isBox) }) ?? true { found[part] = drawing }
        }
    }

    static func boxes(in root: OfficeElement) -> [Box] {
        root.all.filter(isBox).map { box in
            let text = (box.child("textbox")?.all ?? []).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return Box(cell: cell(of: box) ?? "", text: text.isEmpty ? nil : text.joined(separator: " "))
        }
    }

    /// The drawing without the boxes, and the links only they used.
    func withoutBoxes() throws -> (bytes: [UInt8], unused: Set<String>) {
        func references(_ root: OfficeElement) -> Set<String> { Set(root.all.flatMap(\.references)) }
        guard let root else { throw MetadataError.unsupportedStructure(detail: "Office drawing") }
        let cut = try OfficeElement.cutting(bytes, where: Self.isBox)
        return (cut, try references(root).subtracting(references(OfficeElement.parse(cut))))
    }

    private static func isBox(_ shape: OfficeElement) -> Bool { shape.child("ClientData")?.attributes["ObjectType"] == "Note" }

    // MARK: Cells

    private static let maxRows = 1_048_576
    private static let maxColumns = 16_384

    /// The drawing counts rows and columns from 0.
    private static func cell(of box: OfficeElement) -> String? {
        func number(_ name: String, below limit: Int) -> Int? {
            box.child("ClientData")?.child(name).flatMap { Int($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .flatMap { (0..<limit).contains($0) ? $0 : nil }
        }
        guard let row = number("Row", below: maxRows), let column = number("Column", below: maxColumns) else { return nil }
        return letters(column) + "\(row + 1)"
    }

    /// A to Z, then AA, AB and so on.
    private static func letters(_ column: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let last = String(alphabet[column % alphabet.count])
        return column < alphabet.count ? last : letters(column / alphabet.count - 1) + last
    }
}
