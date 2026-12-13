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
        self.id = "\(page)-\(rect.origin.x)-\(rect.origin.y)-\(rect.width)x\(rect.height)-\(source.rawValue)"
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

    public static func detect(in data: Data) -> [FakeRedactionFinding] {
        (try? inspect(in: data)) ?? []
    }

    /// An incomplete scan is an error. Audits must never equate a failed inspection with no matches.
    public static func inspect(in url: URL) throws -> [FakeRedactionFinding] {
        try inspect(in: Data(contentsOf: url, options: .mappedIfSafe))
    }

    private static func inspect(in data: Data) throws -> [FakeRedactionFinding] {
        let file = try PDFFile(bytes: [UInt8](data))
        guard !file.isEncrypted else { throw MetadataError.encryptedPDF }
        if let info = file.trailer["Info"], try file.resolve(info)?.dict == nil {
            throw MetadataError.malformed(detail: "Invalid PDF information dictionary")
        }
        guard let doc = PDFDocument(data: data), !doc.isLocked, doc.pageCount > 0 else {
            throw MetadataError.malformed(detail: "Unreadable PDF")
        }
        var findings: [FakeRedactionFinding] = []
        var seen = Set<String>()

        for pageIndex in 0..<doc.pageCount {
            try Task.checkCancellation()
            guard let page = doc.page(at: pageIndex), let ref = page.pageRef else {
                throw MetadataError.malformed(detail: "Missing PDF page")
            }
            let pageBounds = page.bounds(for: .mediaBox)
            let pageArea = max(1, pageBounds.width * pageBounds.height)

            // 1. Check opaque dark filled vector rectangles in the page's content stream(s).
            for rect in try RectangleScanner.scan(ref) {
                guard isPlausibleRedactionBox(rect, pageArea: pageArea) else { continue }
                if let text = coveredSelectableText(on: page, under: rect) {
                    let finding = FakeRedactionFinding(page: pageIndex + 1, coveredText: text, rect: rect, source: .vectorRectangle)
                    if seen.insert(finding.id).inserted { findings.append(finding) }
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
                    if seen.insert(finding.id).inserted {
                        findings.append(finding)
                    }
                }
            }
        }

        return findings
    }

    /// Rebuild affected pages from pixels only. Unaffected pages are imported as pages,
    /// not painted into a new context. Refuse unsupported document features before committing.
    public static func scrubFakeRedactions(in data: Data, dpi: CGFloat = 216) throws -> Data? {
        let file = try PDFFile(bytes: [UInt8](data))
        guard !file.isEncrypted else { throw MetadataError.encryptedPDF }
        guard !file.isSigned else { throw MetadataError.signedPDF }
        guard dpi.isFinite, (72...600).contains(dpi) else { throw MetadataError.invalidValue(field: "DPI") }
        let findings = try inspect(in: data)
        guard !findings.isEmpty else { return nil }
        guard let source = PDFDocument(data: data), !source.isLocked,
              let root = try file.resolve(file.trailer["Root"])?.dict,
              !["AcroForm", "Outlines", "Names", "StructTreeRoot", "OCProperties"].contains(where: { root[$0] != nil })
        else { throw MetadataError.historyWouldChangeContent }
        let output = PDFDocument()
        output.documentAttributes = source.documentAttributes
        let hits = Dictionary(grouping: findings, by: { $0.page - 1 })
        let boxes: [PDFDisplayBox] = [.mediaBox, .cropBox, .bleedBox, .trimBox, .artBox]
        for index in 0..<source.pageCount {
            try Task.checkCancellation()
            guard let page = source.page(at: index) else { throw MetadataError.historyWouldChangeContent }
            if let covers = hits[index] {
                guard page.rotation == 0, page.annotations.allSatisfy({ annotation in
                    covers.contains { $0.source == .annotation && $0.rect == annotation.bounds }
                }) else { throw MetadataError.historyWouldChangeContent }
                let replacement = try rasterPage(page, covers: covers, dpi: dpi)
                for box in boxes { replacement.setBounds(page.bounds(for: box), for: box) }
                output.insert(replacement, at: index)
            } else {
                guard let copy = page.copy() as? PDFPage else { throw MetadataError.historyWouldChangeContent }
                output.insert(copy, at: index)
            }
        }
        guard let result = output.dataRepresentation(), let check = PDFDocument(data: result),
              check.pageCount == source.pageCount else { throw MetadataError.historyWouldChangeContent }
        for index in 0..<check.pageCount {
            guard let old = source.page(at: index), let new = check.page(at: index),
                  old.rotation == new.rotation,
                  boxes.allSatisfy({ old.bounds(for: $0) == new.bounds(for: $0) }) else {
                throw MetadataError.historyWouldChangeContent
            }
            if hits[index] != nil {
                guard (new.string ?? "").isEmpty, new.annotations.isEmpty else { throw MetadataError.historyWouldChangeContent }
            } else {
                guard old.string == new.string, old.annotations.count == new.annotations.count,
                      zip(old.annotations, new.annotations).allSatisfy({ a, b in
                          a.type == b.type && a.bounds == b.bounds && a.contents == b.contents
                              && a.url == b.url && a.widgetStringValue == b.widgetStringValue
                      }) else { throw MetadataError.historyWouldChangeContent }
            }
        }
        guard try inspect(in: result).isEmpty else { throw MetadataError.historyWouldChangeContent }
        return result
    }

    private static func rasterPage(_ page: PDFPage, covers: [FakeRedactionFinding], dpi: CGFloat) throws -> PDFPage {
        var box = page.bounds(for: .mediaBox)
        let scale = dpi / 72
        let w = ceil(box.width * scale), h = ceil(box.height * scale)
        guard w >= 1, h >= 1, w * h <= 32_000_000, box.origin.x.isFinite, box.origin.y.isFinite,
              let bitmap = CGContext(data: nil, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MetadataError.tooLarge(detail: "PDF page render") }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: w, height: h))
        bitmap.scaleBy(x: w / box.width, y: h / box.height)
        bitmap.translateBy(x: -box.origin.x, y: -box.origin.y)
        page.draw(with: .mediaBox, to: bitmap)
        bitmap.setFillColor(gray: 0, alpha: 1)
        for cover in covers { bitmap.fill(cover.rect) }
        let data = NSMutableData()
        guard let image = bitmap.makeImage(), let consumer = CGDataConsumer(data: data as CFMutableData),
              let pdf = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw MetadataError.historyWouldChangeContent }
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: box)
        pdf.endPDFPage()
        pdf.closePDF()
        guard let page = PDFDocument(data: data as Data)?.page(at: 0) else { throw MetadataError.historyWouldChangeContent }
        return page
    }

    /// Permanently scrubs fake redactions in place at `url`, preserving file system inode, attributes, and timestamps.
    /// Returns `true` if any page was flattened, `false` if no fake redactions were found.
    @discardableResult
    public static func scrubFakeRedactionsInPlace(at url: URL, dpi: CGFloat = 216) throws -> Bool {
        let times = try FileAttributes.times(url, requireRegular: true)
        let data = try Data(contentsOf: url)
        guard let flattened = try scrubFakeRedactions(in: data, dpi: dpi) else { return false }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("redacted-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try flattened.write(to: tmp)
        try FileAttributes.commit(url, with: tmp, original: times, edits: FileAttributes.SystemEdits())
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

}

/// Core Graphics consumes actual PDF objects and skips strings, comments and inline image bytes.
private final class RectangleScanner {
    private struct State {
        var dark = true
        var transform = CGAffineTransform.identity
    }
    private var current = State()
    private var stack: [State] = []
    private var pending: [CGRect] = []
    private var filled: [CGRect] = []
    private var failed = false
    private var remaining = 500_000

    static func scan(_ page: CGPDFPage) throws -> [CGRect] {
        guard let table = CGPDFOperatorTableCreate() else { throw MetadataError.unreadable(detail: "PDF scanner") }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            if state.stack.count >= 256 { state.stop(scanner); return }
            state.stack.append(state.current)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            guard let saved = state.stack.popLast() else { state.stop(scanner); return }
            state.current = saved
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            let ty = state.number(scanner), tx = state.number(scanner), d = state.number(scanner)
            let c = state.number(scanner), b = state.number(scanner), a = state.number(scanner)
            let transform = CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
            state.current.transform = transform.concatenating(state.current.transform)
        }
        CGPDFOperatorTableSetCallback(table, "g") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            state.current.dark = state.number(scanner) <= 0.28
        }
        CGPDFOperatorTableSetCallback(table, "rg") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            let b = state.number(scanner), g = state.number(scanner), r = state.number(scanner)
            state.current.dark = 0.2126 * r + 0.7152 * g + 0.0722 * b <= 0.28
        }
        CGPDFOperatorTableSetCallback(table, "k") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            let k = state.number(scanner), y = state.number(scanner), m = state.number(scanner), c = state.number(scanner)
            state.current.dark = (1 - k) * (1 - 0.2126 * c - 0.7152 * m - 0.0722 * y) <= 0.28
        }
        CGPDFOperatorTableSetCallback(table, "re") { scanner, info in
            guard let state = RectangleScanner.instance(scanner, info) else { return }
            let h = state.number(scanner), w = state.number(scanner), y = state.number(scanner), x = state.number(scanner)
            let rect = CGRect(x: x, y: y, width: w, height: h).applying(state.current.transform).standardized
            guard state.pending.count + state.filled.count < 20_000,
                  rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else {
                state.stop(scanner)
                return
            }
            state.pending.append(rect)
        }
        for op in ["f", "F", "f*", "B", "B*", "b", "b*"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, info in
                guard let state = RectangleScanner.instance(scanner, info) else { return }
                if state.current.dark { state.filled.append(contentsOf: state.pending) }
                state.pending.removeAll(keepingCapacity: true)
            }
        }
        for op in ["n", "S", "s"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, info in
                RectangleScanner.instance(scanner, info)?.pending.removeAll(keepingCapacity: true)
            }
        }
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        let state = RectangleScanner()
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        guard CGPDFScannerScan(scanner), !state.failed else {
            try Task.checkCancellation()
            throw MetadataError.malformed(detail: "PDF content scan incomplete")
        }
        return state.filled
    }

    private static func instance(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) -> RectangleScanner? {
        guard let info else { return nil }
        let state = Unmanaged<RectangleScanner>.fromOpaque(info).takeUnretainedValue()
        state.remaining -= 1
        guard state.remaining >= 0, !Task.isCancelled else { state.stop(scanner); return nil }
        return state
    }

    private func number(_ scanner: CGPDFScannerRef) -> CGFloat {
        var value: CGPDFReal = 0
        guard CGPDFScannerPopNumber(scanner, &value), value.isFinite else { stop(scanner); return 0 }
        return value
    }

    private func stop(_ scanner: CGPDFScannerRef) {
        failed = true
        CGPDFScannerStop(scanner)
    }
}
