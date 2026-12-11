import CoreGraphics
import CoreText
import CryptoKit
import Foundation

/// Verifiable before/after audit record proving what sensitive metadata and document history
/// were detected, removed, and confirmed absent upon read-back verification.
public struct SanitizationCertificate: Codable, Equatable, Sendable {
    public struct FindingSummary: Codable, Equatable, Sendable {
        public let category: String
        public let count: Int
        public let sampleValues: [String]
    }

    public let certificateID: String
    public let generatedAt: String
    public let fileName: String
    public let beforeSHA256: String
    public let afterSHA256: String
    public let beforeByteCount: Int
    public let afterByteCount: Int
    public let beforeFindings: [FindingSummary]
    public let afterFindings: [FindingSummary]
    public let beforeRevisionCount: Int
    public let afterRevisionCount: Int
    public let beforeFakeRedactionCount: Int
    public let afterFakeRedactionCount: Int
    public let removedFieldCount: Int
    public let historyScrubbed: Bool
    public let verifiedClean: Bool

    public init(
        fileName: String,
        beforeSHA256: String,
        afterSHA256: String,
        beforeByteCount: Int,
        afterByteCount: Int,
        beforeFindings: [FindingSummary],
        afterFindings: [FindingSummary],
        beforeRevisionCount: Int,
        afterRevisionCount: Int,
        beforeFakeRedactionCount: Int,
        afterFakeRedactionCount: Int,
        removedFieldCount: Int,
        historyScrubbed: Bool
    ) {
        self.certificateID = UUID().uuidString
        self.generatedAt = ISO8601DateFormatter().string(from: Date())
        self.fileName = fileName
        self.beforeSHA256 = beforeSHA256
        self.afterSHA256 = afterSHA256
        self.beforeByteCount = beforeByteCount
        self.afterByteCount = afterByteCount
        self.beforeFindings = beforeFindings
        self.afterFindings = afterFindings
        self.beforeRevisionCount = beforeRevisionCount
        self.afterRevisionCount = afterRevisionCount
        self.beforeFakeRedactionCount = beforeFakeRedactionCount
        self.afterFakeRedactionCount = afterFakeRedactionCount
        self.removedFieldCount = removedFieldCount
        self.historyScrubbed = historyScrubbed
        self.verifiedClean = afterFindings.isEmpty && afterRevisionCount <= 1 && afterFakeRedactionCount == 0
    }

    /// What a file gives away at one moment. A certificate compares an audit taken before cleaning with
    /// one taken after.
    public struct Audit: Equatable, Sendable {
        public let sha256: String
        public let byteCount: Int
        public let findings: [FindingSummary]
        public let revisionCount: Int
        public let fakeRedactionCount: Int

        /// Hashes the file at `url` and records what has already been found in it.
        public init(of url: URL, findings: [Finding], revisionCount: Int, fakeRedactionCount: Int) throws {
            let digest = try SanitizationCertificate.sha256Hex(of: url)
            sha256 = digest.hash
            byteCount = digest.size
            self.findings = SanitizationCertificate.summarize(findings)
            self.revisionCount = max(1, revisionCount)
            self.fakeRedactionCount = fakeRedactionCount
        }

        /// Audits the file at `url` from scratch: its metadata, recorded history and fake redactions.
        public static func read(_ url: URL, exiftool: ExifTool) async throws -> Audit {
            let sections = try await MetadataFile.load(url, exiftool: exiftool)
            return try Audit(
                of: url,
                findings: Findings.analyze(sections),
                revisionCount: ChangeHistory.read(url)?.revisions ?? 1,
                fakeRedactionCount: FakeRedactionDetector.detect(in: url).count)
        }
    }

    public init(fileName: String, before: Audit, after: Audit, removedFieldCount: Int, historyScrubbed: Bool) {
        self.init(
            fileName: fileName,
            beforeSHA256: before.sha256,
            afterSHA256: after.sha256,
            beforeByteCount: before.byteCount,
            afterByteCount: after.byteCount,
            beforeFindings: before.findings,
            afterFindings: after.findings,
            beforeRevisionCount: before.revisionCount,
            afterRevisionCount: after.revisionCount,
            beforeFakeRedactionCount: before.fakeRedactionCount,
            afterFakeRedactionCount: after.fakeRedactionCount,
            removedFieldCount: removedFieldCount,
            historyScrubbed: historyScrubbed)
    }

    public static func sha256Hex(of url: URL) throws -> (hash: String, size: Int) {
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (digest, data.count)
    }

    public static func summarize(_ findings: [Finding]) -> [FindingSummary] {
        findings.map {
            FindingSummary(category: $0.kind.rawValue, count: $0.fields.count, sampleValues: $0.values)
        }
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }

    /// Renders a clean, vector PDF sanitization compliance certificate using CoreGraphics + CoreText
    /// (thread-safe, headless-safe, and selectable text for legal/compliance archiving).
    public func renderPDF() -> Data {
        let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let out = NSMutableData()
        guard let consumer = CGDataConsumer(data: out as CFMutableData) else { return Data() }
        var mediaBox = pageRect
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return Data() }

        ctx.beginPDFPage(nil)

        let cs = CGColorSpaceCreateDeviceRGB()
        func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(colorSpace: cs, components: [r, g, b, a])!
        }

        let inkPrimary = rgba(0.08, 0.12, 0.22)
        let inkSecondary = rgba(0.38, 0.44, 0.54)
        let inkBlue = rgba(0.14, 0.39, 0.86)
        let inkBody = rgba(0.12, 0.14, 0.18)
        let statusColor = verifiedClean ? rgba(0.10, 0.55, 0.30) : rgba(0.78, 0.42, 0.05)

        let fontTitle = CTFontCreateWithName("Helvetica-Bold" as CFString, 21, nil)
        let fontH2 = CTFontCreateWithName("Helvetica-Bold" as CFString, 12, nil)
        let fontSemi = CTFontCreateWithName("Helvetica-Bold" as CFString, 10, nil)
        let fontBody = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        let fontSub = CTFontCreateWithName("Helvetica" as CFString, 9.5, nil)
        let fontMono = CTFontCreateWithName("Courier" as CFString, 8.8, nil)

        func drawLine(_ text: String, x: CGFloat, topY: CGFloat, font: CTFont, color: CGColor) {
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: color,
            ]
            let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: x, y: pageRect.height - topY)
            CTLineDraw(line, ctx)
        }

        func fillRoundedRect(x: CGFloat, topY: CGFloat, width: CGFloat, height: CGFloat, radius: CGFloat, color: CGColor) {
            let rect = CGRect(x: x, y: pageRect.height - topY - height, width: width, height: height)
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(color)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Top blueprint accent bar
        fillRoundedRect(x: 44, topY: 42, width: 524, height: 4, radius: 2, color: inkBlue)

        var y: CGFloat = 78
        drawLine("File Sanitization Certificate", x: 44, topY: y, font: fontTitle, color: inkPrimary)
        y += 20
        drawLine("Certificate ID: \(certificateID)  |  Generated: \(generatedAt)", x: 44, topY: y, font: fontSub, color: inkSecondary)
        y += 18

        // Verdict pill
        fillRoundedRect(x: 44, topY: y, width: 524, height: 32, radius: 7, color: statusColor.copy(alpha: 0.12)!)
        let verdictText = verifiedClean
            ? "VERIFIED CLEAN — Read-back inspection confirmed zero remaining privacy findings or embedded revisions."
            : "PARTIALLY SANITIZED — \(afterFindings.count) read-only or retained category(ies) remain after verification."
        drawLine(verdictText, x: 56, topY: y + 20, font: fontSemi, color: statusColor)
        y += 56

        // Section 1
        drawLine("1. File Integrity & Cryptographic Digests", x: 44, topY: y, font: fontH2, color: inkBlue)
        y += 22
        let rows: [(String, String, CTFont)] = [
            ("File Name", fileName, fontBody),
            ("Size (Before -> After)", "\(beforeByteCount.formatted()) bytes -> \(afterByteCount.formatted()) bytes", fontBody),
            ("SHA-256 (Before)", beforeSHA256, fontMono),
            ("SHA-256 (After)", afterSHA256, fontMono),
            ("Fields Removed", "\(removedFieldCount)   |   History Scrubbed: \(historyScrubbed ? "Yes" : "No")", fontBody),
            ("Revisions / Fake Redactions", "\(beforeRevisionCount) -> \(afterRevisionCount) revisions   |   \(beforeFakeRedactionCount) -> \(afterFakeRedactionCount) fake redactions", fontBody),
        ]
        for (label, val, font) in rows {
            drawLine(label, x: 44, topY: y, font: fontSub, color: inkSecondary)
            drawLine(val, x: 185, topY: y, font: font, color: inkBody)
            y += 19
        }

        // Section 2
        y += 16
        drawLine("2. Detected Before Sanitization", x: 44, topY: y, font: fontH2, color: inkBlue)
        y += 20
        if beforeFindings.isEmpty {
            drawLine("No privacy findings detected before sanitization.", x: 44, topY: y, font: fontSub, color: inkSecondary)
            y += 18
        } else {
            for f in beforeFindings.prefix(10) {
                let sample = f.sampleValues.prefix(2).joined(separator: ", ")
                let line = "- \(f.category.uppercased()) (\(f.count) field(s)): \(sample)"
                drawLine(String(line.prefix(96)), x: 50, topY: y, font: fontBody, color: inkBody)
                y += 17
            }
        }

        // Section 3
        y += 16
        drawLine("3. Post-Clean Read-Back Verification", x: 44, topY: y, font: fontH2, color: inkBlue)
        y += 20
        if afterFindings.isEmpty {
            drawLine("- Confirmed 0 sensitive metadata categories remaining after independent read-back.", x: 50, topY: y, font: fontBody, color: inkBody)
            y += 18
        } else {
            for f in afterFindings.prefix(8) {
                let line = "- Retained \(f.category.uppercased()) (\(f.count) field(s))"
                drawLine(line, x: 50, topY: y, font: fontBody, color: inkBody)
                y += 17
            }
        }

        // Footer divider & caption
        fillRoundedRect(x: 44, topY: 736, width: 524, height: 0.75, radius: 0, color: rgba(0.84, 0.86, 0.90))
        drawLine("Generated locally on-device. No file contents were uploaded during inspection or sanitization.", x: 44, topY: 754, font: fontSub, color: inkSecondary)

        ctx.endPDFPage()
        ctx.closePDF()
        return out as Data
    }
}
