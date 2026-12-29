import CoreGraphics
import CoreText
import Foundation

extension SanitizationCertificate {
    /// A single A4 page. All evidence is aggregated, including categories beyond the first screenful.
    public func renderPDF(language: String? = nil) -> Data {
        let output = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return Data() }
        context.beginPDFPage(nil)
        let bundle = MetadataError.messages
        let preferred = language.map { [$0] } ?? Locale.preferredLanguages
        let selected = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: preferred).first
        let localized = selected.flatMap { bundle.url(forResource: $0, withExtension: "lproj") }.flatMap(Bundle.init(url:))
        CertificatePage(context: context, messages: localized ?? bundle).draw(self)
        context.endPDFPage()
        context.closePDF()
        return output as Data
    }
}

private struct CertificatePage {
    let context: CGContext
    let messages: Bundle
    private let ink = CGColor(red: 0.07, green: 0.15, blue: 0.23, alpha: 1)
    private let secondary = CGColor(red: 0.30, green: 0.38, blue: 0.45, alpha: 1)
    private let rule = CGColor(red: 0.81, green: 0.85, blue: 0.87, alpha: 1)
    private let teal = CGColor(red: 0, green: 0.39, blue: 0.35, alpha: 1)

    private func local(_ key: String) -> String {
        messages.localizedString(forKey: key, value: key, table: nil)
    }

    private func fill(_ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ height: CGFloat, _ color: CGColor) {
        context.setFillColor(color)
        context.fill(CGRect(x: x, y: 842 - top - height, width: width, height: height))
    }

    private func text(_ value: String, _ x: CGFloat, _ baseline: CGFloat, _ maxWidth: CGFloat,
                      _ size: CGFloat = 10, _ face: String = "Helvetica", _ color: CGColor? = nil,
                      right: Bool = false, spacing: CGFloat = 0) {
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName(face as CFString, size, nil),
            .init(kCTForegroundColorAttributeName as String): color ?? ink,
            .init(kCTKernAttributeName as String): spacing
        ]
        func line(_ string: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        }
        let original = line(value)
        let originalWidth = CGFloat(CTLineGetTypographicBounds(original, nil, nil, nil))
        let scale = max(0.80, min(1, maxWidth / max(1, originalWidth)))
        let visible = CTLineCreateTruncatedLine(original, Double(maxWidth / scale), .middle, line("…")) ?? original
        let width = CGFloat(CTLineGetTypographicBounds(visible, nil, nil, nil)) * scale
        context.saveGState()
        context.translateBy(x: right ? x + maxWidth - width : x, y: 842 - baseline)
        context.scaleBy(x: scale, y: scale)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(visible, context)
        context.restoreGState()
    }

    func draw(_ report: SanitizationCertificate) {
        let bold = "Helvetica-Bold", mono = "Menlo-Regular"
        let passed = report.verifiedClean
        let tone = passed ? teal : CGColor(red: 0.57, green: 0.28, blue: 0.02, alpha: 1)
        let wash = passed ? CGColor(red: 0.92, green: 0.97, blue: 0.96, alpha: 1)
                          : CGColor(red: 1, green: 0.96, blue: 0.89, alpha: 1)

        // A stack of three leaves, drawn as vectors so the mark stays sharp on paper.
        for index in 0..<3 {
            let y = CGFloat(790 - index * 5)
            context.move(to: .init(x: 47, y: y))
            context.addLine(to: .init(x: 57, y: y - 4))
            context.addLine(to: .init(x: 67, y: y))
            context.setStrokeColor(teal)
            context.setLineWidth(2.4)
            context.strokePath()
        }
        text(local("Privacy review").uppercased(), 80, 63, 240, 9, bold, teal, spacing: 1.45)
        text(report.generatedAt.replacingOccurrences(of: "T", with: "  ").replacingOccurrences(of: "Z", with: " UTC"),
             338, 63, 210, 9, mono, secondary, right: true)
        fill(47, 84, 501, 1, ink)
        text(local("Sanitization certificate"), 46, 137, 503, 34, "TimesNewRomanPSMT")
        let safeName = report.fileName.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }
        text(String(safeName), 48, 165, 499, 12, bold, secondary)
        fill(47, 192, 501, 65, wash)
        fill(47, 192, 3, 65, tone)
        context.setStrokeColor(tone)
        context.setLineWidth(1.5)
        context.strokeEllipse(in: CGRect(x: 68, y: 606, width: 23, height: 23))
        if passed {
            context.move(to: .init(x: 74, y: 617))
            context.addLine(to: .init(x: 78, y: 613))
            context.addLine(to: .init(x: 85, y: 622))
            context.strokePath()
        } else {
            text("!", 77, 229, 10, 14, bold, tone)
        }
        let unchecked = report.remaining.filter { $0.category == SanitizationCertificate.FindingSummary.notChecked }
        let verdict = passed ? "No findings in the checks below"
            : report.remaining == unchecked ? "This file could not be fully checked" : "Review the remaining findings"
        text(local(verdict), 107, 221, 417, 15, bold, tone)
        let fields = local("Fields removed") + "   " + report.removedFieldCount.formatted()
        let gap = unchecked.isEmpty ? "" : "   ·   " + local("Comments, notes and hidden content were not fully checked")
        text(fields + gap, 107, 241, 419, 10, "Helvetica", tone)

        text(local("Read-back results"), 47, 302, 265, 15, bold)
        text(local("Before"), 318, 302, 105, 10, bold, secondary, right: true)
        text(local("After"), 439, 302, 109, 10, bold, secondary, right: true)
        fill(47, 316, 501, 1, ink)
        func count(_ values: [SanitizationCertificate.FindingSummary], details: Bool) -> Int {
            values.filter { $0.category.hasPrefix("detail.") == details }.reduce(0) { $0 + $1.count }
        }
        /// Nil instead of a zero that nobody can vouch for.
        func looked(_ count: Int) -> Int? { unchecked.isEmpty || count > 0 ? count : nil }
        let rows: [(label: String, before: Int?, after: Int?)] = [
            ("Metadata matches", count(report.beforeFindings, details: false), count(report.afterFindings, details: false)),
            ("Sensitive values", count(report.beforeFindings, details: true), count(report.afterFindings, details: true)),
            ("Earlier document versions", looked(max(0, report.beforeRevisionCount - 1)), looked(max(0, report.afterRevisionCount - 1))),
            ("Changes, comments and notes", looked(report.beforeChangeCount), looked(report.afterChangeCount)),
            ("Hidden content", looked(report.beforeHiddenCount), looked(report.afterHiddenCount)),
            ("Possible incomplete redactions", report.beforeFakeRedactionCount, report.afterFakeRedactionCount),
            ("File size in bytes", report.beforeByteCount, report.afterByteCount)
        ]
        for (index, row) in rows.enumerated() {
            let baseline = CGFloat(339 + index * 30)
            let color = index == rows.count - 1 ? ink : row.after.map { $0 == 0 ? teal : tone } ?? secondary
            text(local(row.label), 47, baseline, 265, 11)
            text(row.before?.formatted() ?? "—", 306, baseline, 117, 10.5, mono, secondary, right: true)
            text(row.after?.formatted() ?? "—", 433, baseline, 115, 10.5, "Menlo-Bold", color, right: true)
            fill(47, baseline + 10, 501, 0.65, rule)
        }

        text(local("File fingerprints"), 47, 566, 380, 15, bold)
        text("SHA-256", 435, 566, 113, 10, mono, secondary, right: true)
        fill(47, 581, 501, 1, ink)
        for (index, digest) in [report.beforeSHA256, report.afterSHA256].enumerated() {
            let y = CGFloat(608 + 39 * index)
            text(local(index == 0 ? "Before" : "After"), 47, y, 81, 10, bold, secondary)
            text(digest, 134, y, 414, 10.2, mono)
            fill(47, y + 13, 501, 0.65, rule)
        }
        text(local("Checks cover supported metadata and document history. Review the visible content separately."),
             47, 703, 501, 9.5, "Helvetica", secondary)
        text(local("SHA-256 covers the file bytes only. Metadata values are omitted from this record."),
             47, 720, 501, 9.5, "Helvetica", secondary)
        fill(47, 760, 501, 0.9, ink)
        text(local("Certificate ID").uppercased(), 47, 784, 218, 8.5, bold, teal, spacing: 1)
        text(report.certificateID, 273, 784, 275, 9.2, mono, secondary, right: true)
    }
}
