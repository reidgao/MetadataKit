import CoreGraphics
import Foundation
import PDFKit

/// A suspected "fake redaction" in a PDF: an opaque dark rectangle or annotation drawn over
/// text that remains selectable and extractable in the underlying PDF text stream.
public struct FakeRedactionFinding: Identifiable, Hashable, Codable, Sendable {
    public enum Source: String, Codable, Sendable {
        case vectorRectangle
        case annotation
    }

    public let id: String
    /// 1-based page number.
    public let page: Int
    /// Selectable text still extractable beneath the opaque cover.
    public let coveredText: String
    /// Bounding box of the covering rectangle in PDF page coordinates.
    public let rectX: Double
    public let rectY: Double
    public let rectWidth: Double
    public let rectHeight: Double
    public let source: Source

    public init(page: Int, coveredText: String, rect: CGRect, source: Source) {
        self.id = "\(page)-\(Int(rect.origin.x))-\(Int(rect.origin.y))-\(Int(rect.width))x\(Int(rect.height))-\(source.rawValue)"
        self.page = page
        self.coveredText = coveredText
        self.rectX = Double(rect.origin.x)
        self.rectY = Double(rect.origin.y)
        self.rectWidth = Double(rect.width)
        self.rectHeight = Double(rect.height)
        self.source = source
    }

    public var rect: CGRect {
        CGRect(x: rectX, y: rectY, width: rectWidth, height: rectHeight)
    }
}

/// Scans PDFs for opaque dark shapes or annotations drawn over still-selectable text,
/// and can permanently flatten affected pages so hidden text cannot be copied or extracted.
public enum FakeRedactionDetector {
    /// Inspects every page of a PDF file for opaque covers hiding selectable text.
    public static func detect(in url: URL) -> [FakeRedactionFinding] {
        guard url.pathExtension.lowercased() == "pdf",
              let data = try? Data(contentsOf: url) else { return [] }
        return detect(in: data)
    }

    /// Inspects PDF bytes in memory for fake redactions.
    public static func detect(in data: Data) -> [FakeRedactionFinding] {
        guard let doc = PDFDocument(data: data), !doc.isLocked, doc.pageCount > 0 else { return [] }
        let bytes = [UInt8](data)
        let pageStreams = extractPageContentStreams(bytes: bytes)

        var findings: [FakeRedactionFinding] = []
        var seen = Set<String>()

        for pageIndex in 0..<doc.pageCount {
            guard let page = doc.page(at: pageIndex) else { continue }
            let pageBounds = page.bounds(for: .mediaBox)
            let pageArea = max(1, pageBounds.width * pageBounds.height)

            // 1. Check opaque dark filled vector rectangles in the page's content stream(s).
            if pageIndex < pageStreams.count {
                let darkRects = parseDarkFilledRectangles(in: pageStreams[pageIndex])
                for rect in darkRects {
                    guard isPlausibleRedactionBox(rect, pageArea: pageArea) else { continue }
                    if let text = coveredSelectableText(on: page, under: rect) {
                        let finding = FakeRedactionFinding(
                            page: pageIndex + 1,
                            coveredText: text,
                            rect: rect,
                            source: .vectorRectangle
                        )
                        if seen.insert("\(pageIndex + 1)|\(text)").inserted {
                            findings.append(finding)
                        }
                    }
                }
            }

            // 2. Check opaque dark annotations (Square, Redact, Ink, Highlight) overlapping text.
            for annot in page.annotations {
                let type = (annot.type ?? "").lowercased()
                guard ["square", "redact", "ink", "highlight", "freetext"].contains(type) else { continue }
                let rect = annot.bounds
                guard isPlausibleRedactionBox(rect, pageArea: pageArea) else { continue }
                guard isDarkOpaqueColor(annot.interiorColor) || isDarkOpaqueColor(annot.color) else { continue }
                if let text = coveredSelectableText(on: page, under: rect) {
                    let finding = FakeRedactionFinding(
                        page: pageIndex + 1,
                        coveredText: text,
                        rect: rect,
                        source: .annotation
                    )
                    if seen.insert("\(pageIndex + 1)|\(text)").inserted {
                        findings.append(finding)
                    }
                }
            }
        }

        return findings
    }

    /// Permanently flattens only the pages containing fake redactions into high-DPI raster PDF pages
    /// while preserving unaffected pages intact, guaranteeing hidden text underneath cannot be extracted.
    /// Returns the cleaned PDF bytes, or `nil` if no fake redactions were found.
    public static func scrubFakeRedactions(in data: Data, dpi: CGFloat = 216) throws -> Data? {
        let findings = detect(in: data)
        guard !findings.isEmpty,
              let srcDoc = PDFDocument(data: data),
              !srcDoc.isLocked else { return nil }

        let affectedPages = Set(findings.map { $0.page - 1 })
        let outData = NSMutableData()
        guard let consumer = CGDataConsumer(data: outData as CFMutableData) else { return nil }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdfCtx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return nil }

        let scale = dpi / 72.0
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        for pageIndex in 0..<srcDoc.pageCount {
            guard let page = srcDoc.page(at: pageIndex) else { continue }
            var box = page.bounds(for: .mediaBox)
            if box.width <= 0 || box.height <= 0 { box = CGRect(x: 0, y: 0, width: 612, height: 792) }

            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
            pdfCtx.beginPDFPage(pageInfo as CFDictionary)

            if affectedPages.contains(pageIndex) {
                let pxW = max(1, Int((box.width * scale).rounded()))
                let pxH = max(1, Int((box.height * scale).rounded()))
                if let bmp = CGContext(
                    data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
                    space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) {
                    bmp.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                    bmp.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
                    bmp.scaleBy(x: scale, y: scale)
                    bmp.translateBy(x: -box.origin.x, y: -box.origin.y)
                    page.draw(with: .mediaBox, to: bmp)
                    if let cgImage = bmp.makeImage() {
                        pdfCtx.draw(cgImage, in: CGRect(origin: .zero, size: box.size))
                    }
                }
            } else {
                pdfCtx.saveGState()
                pdfCtx.translateBy(x: -box.origin.x, y: -box.origin.y)
                page.draw(with: .mediaBox, to: pdfCtx)
                pdfCtx.restoreGState()
            }

            pdfCtx.endPDFPage()
        }

        pdfCtx.closePDF()
        return outData as Data
    }

    /// Permanently scrubs fake redactions in place at `url`, preserving file system inode, attributes, and timestamps.
    /// Returns `true` if any page was flattened, `false` if no fake redactions were found.
    @discardableResult
    public static func scrubFakeRedactionsInPlace(at url: URL, dpi: CGFloat = 216) throws -> Bool {
        let data = try Data(contentsOf: url)
        guard let flattened = try scrubFakeRedactions(in: data, dpi: dpi) else { return false }
        let times = try FileAttributes.times(url)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("redacted-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try flattened.write(to: tmp)
        try FileAttributes.overwrite(url, with: tmp, times: times)
        return true
    }

    // MARK: - Helpers

    private static func isPlausibleRedactionBox(_ rect: CGRect, pageArea: CGFloat) -> Bool {
        let w = abs(rect.width), h = abs(rect.height)
        guard w >= 14, h >= 7 else { return false }
        // Ignore full-page dark backgrounds.
        guard (w * h) / pageArea < 0.65 else { return false }
        return true
    }

    private static func isDarkOpaqueColor(_ color: NSColor?) -> Bool {
        guard let color = color?.usingColorSpace(.deviceRGB) else { return false }
        guard color.alphaComponent >= 0.85 else { return false }
        let lum = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
        return lum <= 0.28
    }

    private static func coveredSelectableText(on page: PDFPage, under rect: CGRect) -> String? {
        let normalized = rect.standardized
        // Slightly inset vertically to avoid grabbing adjacent lines merely touching the border.
        let probe = normalized.insetBy(dx: min(2, normalized.width * 0.1), dy: min(2, normalized.height * 0.15))
        guard let sel = page.selection(for: probe),
              let raw = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let cleaned = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard cleaned.count >= 2 else { return nil }
        return cleaned.count > 120 ? String(cleaned.prefix(120)) + "…" : cleaned
    }

    /// Walks the PDF catalog -> Pages tree using `PDFFile` to decompress each page's content stream(s).
    private static func extractPageContentStreams(bytes: [UInt8]) -> [String] {
        guard let file = try? PDFFile(bytes: bytes),
              let rootDict = (try? file.resolve(file.trailer["Root"]))?.dict,
              let pagesRef = rootDict["Pages"]?.ref else { return [] }

        var results: [String] = []
        var visited = Set<Int>()

        func decodedStream(_ num: Int) -> String {
            guard let obj = try? file.object(num),
                  let range = obj.stream,
                  let dict = obj.value.dict,
                  let decoded = try? file.decode(Array(file.bytes[range]), dict: dict) else { return "" }
            return String(decoding: decoded, as: UTF8.self)
        }

        func walk(_ num: Int) {
            guard visited.insert(num).inserted,
                  let dict = (try? file.value(num))?.dict else { return }
            if case .name("Pages")? = dict["Type"] {
                if case .array(let kids)? = try? file.resolve(dict["Kids"]) {
                    for kid in kids {
                        if let r = kid.ref { walk(r.num) }
                    }
                }
            } else if case .name("Page")? = dict["Type"] {
                var combined = ""
                if let cRef = dict["Contents"]?.ref {
                    combined = decodedStream(cRef.num)
                } else if case .array(let arr)? = try? file.resolve(dict["Contents"]) {
                    for item in arr {
                        if let r = item.ref {
                            combined += "\n" + decodedStream(r.num)
                        }
                    }
                }
                results.append(combined)
            }
        }

        walk(pagesRef.num)
        return results
    }

    /// Lightweight PDF content-stream interpreter tracking fill color (`g`, `rg`, `k`), CTM stack (`q`/`Q`/`cm`),
    /// and filled rectangles (`x y w h re` followed by `f`, `F`, `f*`, `B`, `B*`).
    static func parseDarkFilledRectangles(in stream: String) -> [CGRect] {
        struct GState {
            var isDarkFill = true // PDF default non-stroking color is black (0 g)
            var ctm = CGAffineTransform.identity
        }

        let tokens = tokenizePDFStream(stream)
        var state = GState()
        var stack: [GState] = []
        var operands: [String] = []
        var pendingRects: [CGRect] = []
        var darkFilled: [CGRect] = []

        func num(_ idx: Int) -> CGFloat? {
            guard idx >= 0, idx < operands.count else { return nil }
            return Double(operands[idx]).map { CGFloat($0) }
        }

        for tok in tokens {
            switch tok {
            case "q":
                stack.append(state)
                operands.removeAll()
            case "Q":
                if let prev = stack.popLast() { state = prev }
                operands.removeAll()
            case "cm":
                if operands.count >= 6,
                   let a = num(operands.count - 6), let b = num(operands.count - 5),
                   let c = num(operands.count - 4), let d = num(operands.count - 3),
                   let tx = num(operands.count - 2), let ty = num(operands.count - 1) {
                    let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
                    state.ctm = m.concatenating(state.ctm)
                }
                operands.removeAll()
            case "g":
                if let gray = num(operands.count - 1) {
                    state.isDarkFill = gray <= 0.28
                }
                operands.removeAll()
            case "rg":
                if operands.count >= 3,
                   let r = num(operands.count - 3), let g = num(operands.count - 2), let b = num(operands.count - 1) {
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    state.isDarkFill = lum <= 0.28
                }
                operands.removeAll()
            case "k":
                if operands.count >= 4,
                   let c = num(operands.count - 4), let m = num(operands.count - 3),
                   let y = num(operands.count - 2), let k = num(operands.count - 1) {
                    let r = (1 - c) * (1 - k)
                    let g = (1 - m) * (1 - k)
                    let b = (1 - y) * (1 - k)
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    state.isDarkFill = lum <= 0.28
                }
                operands.removeAll()
            case "re":
                if operands.count >= 4,
                   let x = num(operands.count - 4), let y = num(operands.count - 3),
                   let w = num(operands.count - 2), let h = num(operands.count - 1) {
                    let rect = CGRect(x: x, y: y, width: w, height: h).applying(state.ctm).standardized
                    pendingRects.append(rect)
                }
                operands.removeAll()
            case "f", "F", "f*", "B", "B*", "b", "b*":
                if state.isDarkFill && !pendingRects.isEmpty {
                    darkFilled.append(contentsOf: pendingRects)
                }
                pendingRects.removeAll()
                operands.removeAll()
            case "S", "s", "n", "W", "W*":
                pendingRects.removeAll()
                operands.removeAll()
            default:
                // Operators are alphabetic keywords not starting with a digit, sign, '.', '/', '(', '<', '['.
                if let first = tok.first, first.isLetter || first == "*" || first == "'" || first == "\"" {
                    operands.removeAll()
                } else {
                    operands.append(tok)
                }
            }
        }

        return darkFilled
    }

    private static func tokenizePDFStream(_ s: String) -> [String] {
        var tokens: [String] = []
        let chars = Array(s.unicodeScalars)
        let n = chars.count
        var i = 0

        func isWS(_ u: UnicodeScalar) -> Bool {
            u == " " || u == "\t" || u == "\r" || u == "\n" || u == "\u{0C}" || u == "\0"
        }
        func isDelim(_ u: UnicodeScalar) -> Bool {
            u == "(" || u == ")" || u == "<" || u == ">" || u == "[" || u == "]" || u == "{" || u == "}" || u == "/" || u == "%"
        }

        while i < n {
            let c = chars[i]
            if isWS(c) { i += 1; continue }
            if c == "%" {
                while i < n && chars[i] != "\n" && chars[i] != "\r" { i += 1 }
                continue
            }
            if c == "(" {
                var depth = 1; i += 1
                while i < n && depth > 0 {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == "(" { depth += 1 }
                    else if chars[i] == ")" { depth -= 1 }
                    i += 1
                }
                tokens.append("(str)")
                continue
            }
            if c == "<" {
                if i + 1 < n && chars[i + 1] == "<" { i += 2; continue }
                i += 1
                while i < n && chars[i] != ">" { i += 1 }
                if i < n { i += 1 }
                tokens.append("<hex>")
                continue
            }
            if c == ">" && i + 1 < n && chars[i + 1] == ">" { i += 2; continue }
            if c == "[" || c == "]" || c == "{" || c == "}" { i += 1; continue }
            if c == "/" {
                let start = i; i += 1
                while i < n && !isWS(chars[i]) && !isDelim(chars[i]) { i += 1 }
                tokens.append(String(String.UnicodeScalarView(chars[start..<i])))
                continue
            }
            let start = i
            while i < n && !isWS(chars[i]) && !isDelim(chars[i]) { i += 1 }
            tokens.append(String(String.UnicodeScalarView(chars[start..<i])))
        }
        return tokens
    }
}
