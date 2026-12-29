import Foundation
import PDFKit
import Testing
@testable import MetadataKit

struct GrowthEngineTests {
    // MARK: - Presets & Clean Copy

    @Test func presetsSelectExpectedCategoriesAndHistoryFlags() {
        let url = URL(fileURLWithPath: "/tmp/contract.pdf")
        let sections = [
            FieldSection(title: "PDF", fields: [
                Field(id: FieldID(group: "PDF", name: "Author"), value: "Alex", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "Producer"), value: "Acrobat", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "Title"), value: "Agreement", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "GPS", fields: [
                Field(id: FieldID(group: "GPS", name: "GPSLatitude"), value: "37.8 N", isEditable: true, isDeletable: true),
            ], isGroupDeletable: true),
        ]

        let social = BatchPlanner.planPreset(url: url, sections: sections, hasRemovableHistory: false, preset: .socialSafe)
        #expect(social.changes.deletions.contains(FieldID(group: "GPS", name: "all")))
        #expect(!social.changes.deletions.contains(FieldID(group: "PDF", name: "Author")))
        #expect(!social.removesHistory)

        let legal = BatchPlanner.planPreset(url: url, sections: sections, hasRemovableHistory: false, preset: .legalClean)
        #expect(legal.changes.deletions.contains(FieldID(group: "PDF", name: "Author")))
        #expect(legal.changes.deletions.contains(FieldID(group: "PDF", name: "Producer")))
        #expect(!legal.changes.deletions.contains(FieldID(group: "PDF", name: "Title")))

        #expect(MetadataFile.defaultCleanCopyName(for: url) == "contract_clean.pdf")
    }

    // MARK: - Time Shift

    @Test func timeShiftPreservesExifIsoAndPdfFormats() {
        let plus2h30m = TimeShiftOffset(hours: 2, minutes: 30)
        #expect(plus2h30m.formatted == "+2h 30m")

        #expect(MetadataTimeShift.shift("2026:03:01 22:45:10", by: plus2h30m) == "2026:03:02 01:15:10")
        #expect(MetadataTimeShift.shift("2026:03:01 22:45:10.125+08:00", by: plus2h30m) == "2026:03:02 01:15:10.125+08:00")
        #expect(MetadataTimeShift.shift("2026-03-01T10:00:00Z", by: TimeShiftOffset(hours: -3)) == "2026-03-01T07:00:00Z")
        #expect(MetadataTimeShift.shift("D:20260301100000Z", by: TimeShiftOffset(minutes: 45)) == "D:20260301104500Z")
        #expect(MetadataTimeShift.shift("0000:00:00 00:00:00", by: plus2h30m) == nil)
    }

    // MARK: - Two-file Metadata Diff

    @Test func metadataDiffDetectsChangedOnlyLeftOnlyRightAndSame() {
        let left = [FieldSection(title: "EXIF", fields: [
            Field(id: FieldID(group: "EXIF", name: "Make"), value: "Apple", isEditable: true, isDeletable: true),
            Field(id: FieldID(group: "EXIF", name: "Artist"), value: "Alice", isEditable: true, isDeletable: true),
            Field(id: FieldID(group: "EXIF", name: "GPSLatitude"), value: "37.8", isEditable: true, isDeletable: true),
        ])]
        let right = [FieldSection(title: "EXIF", fields: [
            Field(id: FieldID(group: "EXIF", name: "Make"), value: "Apple", isEditable: true, isDeletable: true),
            Field(id: FieldID(group: "EXIF", name: "Artist"), value: "Bob", isEditable: true, isDeletable: true),
            Field(id: FieldID(group: "EXIF", name: "Copyright"), value: "© 2026", isEditable: true, isDeletable: true),
        ])]

        let summary = MetadataDiff.compare(left: left, right: right)
        #expect(summary.sameCount == 1)
        #expect(summary.changedCount == 1)
        #expect(summary.onlyLeftCount == 1)
        #expect(summary.onlyRightCount == 1)
        #expect(summary.differenceCount == 3)
    }

    // MARK: - PDF Fake Redaction Detection & True Scrub

    @Test func detectsAndPermanentlyScrubsFakeRedactionInPDF() throws {
        // Synthesize a minimal PDF with selectable text covered by an opaque black rectangle.
        let content =
            "BT /F1 12 Tf 48 600 Td (Public Header) Tj ET\n" +
            "BT /F1 12 Tf 48 540 Td (Secret Salary: $99,500) Tj ET\n" +
            "0 0 0 rg 44 535 190 18 re f\n"
        let contentBytes = Array(content.utf8)
        let objs: [(Int, String)] = [
            (1, "<</Type/Catalog/Pages 2 0 R>>"),
            (2, "<</Type/Pages/Kids[3 0 R]/Count 1>>"),
            (3, "<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>"),
            (4, "<</Length \(contentBytes.count)>>stream\n\(content)\nendstream"),
            (5, "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"),
        ]
        var pdf = "%PDF-1.6\n"
        var offsets: [Int: Int] = [:]
        for (n, body) in objs {
            offsets[n] = pdf.utf8.count
            pdf += "\(n) 0 obj\n\(body)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 6\n0000000000 65535 f \n"
        for n in 1...5 {
            pdf += String(format: "%010d 00000 n \n", offsets[n]!)
        }
        pdf += "trailer\n<</Size 6/Root 1 0 R>>\nstartxref\n\(xref)\n%%EOF\n"
        let pdfData = Data(pdf.utf8)

        let findings = FakeRedactionDetector.detect(in: pdfData)
        #expect(findings.count == 1)
        #expect(findings.first?.page == 1)
        #expect(findings.first?.coveredText.contains("99,500") == true)

        let scrubbed = try FakeRedactionDetector.scrubFakeRedactions(in: pdfData)
        #expect(scrubbed != nil)
        let afterFindings = FakeRedactionDetector.detect(in: scrubbed!)
        #expect(afterFindings.isEmpty)
        let afterText = PDFDocument(data: scrubbed!)?.page(at: 0)?.string ?? ""
        #expect(!afterText.contains("99,500"))
    }

    // MARK: - Authenticity, Timestamp Anomaly & AI Provenance

    @Test func authenticityFlagsTimestampInversionAuthorMismatchAndAIProvenance() {
        let sections = [
            FieldSection(title: "EXIF", fields: [
                Field(id: FieldID(group: "EXIF", name: "CreateDate"), value: "2026:03:05 12:00:00", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "EXIF", name: "ModifyDate"), value: "2026:03:01 09:00:00", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "EXIF", name: "Software"), value: "Adobe Photoshop 26.0", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "XMP", name: "DigitalSourceType"), value: "http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "Core", name: "Author"), value: "Alice", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "Core", name: "LastModifiedBy"), value: "Bob", isEditable: true, isDeletable: true),
            ]),
        ]
        let report = AuthenticityAnalyzer.analyze(
            url: URL(fileURLWithPath: "/tmp/nonexistent.jpg"),
            sections: sections,
            history: nil
        )
        let kinds = Set(report.signals.map(\.kind))
        #expect(kinds.contains(.timestampAnomaly))
        #expect(kinds.contains(.authorMismatch))
        #expect(kinds.contains(.aiGenerated))
        #expect(kinds.contains(.editingSoftware))
        #expect(report.aiGenerator != nil)
    }

    // MARK: - Sanitization Certificate (JSON & PDF)

    @Test func sanitizationCertificateProducesValidJSONAndPDF() throws {
        let before = SanitizationCertificate.Audit(
            sha256: String(repeating: "a", count: 64), byteCount: 120_000,
            findings: [.init(category: "people", count: 2)], revisionCount: 3, recordedChangeCount: 2,
            fakeRedactionCount: 1, hiddenCount: 0, remaining: [.init(category: "people", count: 2), .init(category: "earlierVersion", count: 2)],
            fields: [FieldID(group: "PDF", name: "Author")])
        let after = SanitizationCertificate.Audit(
            sha256: String(repeating: "b", count: 64), byteCount: 98_500, findings: [], revisionCount: 1,
            recordedChangeCount: 0, fakeRedactionCount: 0, hiddenCount: 0, remaining: [], fields: [])
        let cert = SanitizationCertificate(fileName: "Contract_Final.pdf", before: before, after: after)
        #expect(cert.removedFieldCount == 1)
        #expect(cert.historyScrubbed)
        #expect(!SanitizationCertificate(fileName: "copy.pdf", before: before, after: before).verifiedClean)
        #expect(cert.verifiedClean)
        let json = try cert.encodeJSON()
        let decoded = try JSONDecoder().decode(SanitizationCertificate.self, from: json)
        #expect(decoded == cert)

        let pdf = cert.renderPDF()
        #expect(pdf.count > 1000)
        let rendered = PDFDocument(data: pdf)
        #expect(rendered?.pageCount == 1)
        #expect(rendered?.page(at: 0)?.string?.contains("Contract_Final.pdf") == true)
    }

    // MARK: - End-to-End Integration (Real Files: Export Clean Copy, Presets, TimeShift, Diff, C2PA, In-Place Redaction Scrub)

    @Test func endToEndCleanCopyLeavesOriginalUntouchedAndVerifiesDiff() async throws {
        let fixturesDir = Bundle.module.resourceURL!.appendingPathComponent("Fixtures", isDirectory: true)
        let srcOrig = fixturesDir.appendingPathComponent("Tracked.docx")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-clean-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let workingSrc = tmp.appendingPathComponent("Tracked.docx")
        try FileManager.default.copyItem(at: srcOrig, to: workingSrc)
        let beforeDigest = try SanitizationCertificate.sha256Hex(of: workingSrc)

        let exiftool = ExifTool(script: URL(fileURLWithPath: "/usr/bin/false"))
        let beforeSections = try await MetadataFile.load(workingSrc, exiftool: exiftool)
        let beforeHistory = ChangeHistory.read(workingSrc)
        #expect(beforeHistory?.changes.isEmpty == false)

        let plan = BatchPlanner.planPreset(url: workingSrc, sections: beforeSections, hasRemovableHistory: HistoryCleaner.hasRemovableHistory(workingSrc),
                                           preset: .legalClean)
        #expect(plan.removesHistory)
        #expect(plan.removalCount > 0)

        let cleanDest = tmp.appendingPathComponent(MetadataFile.defaultCleanCopyName(for: workingSrc))
        _ = try await MetadataFile.exportCleanCopy(from: workingSrc, to: cleanDest, changes: plan.changes, exiftool: exiftool)

        // Source must remain byte-for-byte untouched!
        let srcAfterDigest = try SanitizationCertificate.sha256Hex(of: workingSrc)
        #expect(srcAfterDigest.hash == beforeDigest.hash)

        // Clean copy must have tracked changes & author/company/paths scrubbed!
        let afterSections = try await MetadataFile.load(cleanDest, exiftool: exiftool)
        let afterHistory = ChangeHistory.read(cleanDest)
        #expect(afterHistory?.changes.isEmpty ?? true)

        let diff = MetadataDiff.compare(left: beforeSections, right: afterSections)
        #expect(diff.onlyLeftCount >= 2)
    }

    @Test func endToEndC2PARawHeaderAndInPlaceFakeRedactionScrub() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-c2pa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. C2PA raw JUMBF bytes detection
        let c2paFile = tmp.appendingPathComponent("synthetic_c2pa.jpg")
        let fakeHeader = Data([0xFF, 0xD8, 0xFF, 0xE1]) + Data("jumb....c2pa....trainedAlgorithmicMedia".utf8)
        try fakeHeader.write(to: c2paFile)
        let report = AuthenticityAnalyzer.analyze(url: c2paFile, sections: [], history: nil)
        #expect(report.hasC2PA)
        #expect(report.aiGenerator != nil)
        #expect(report.signals.contains { $0.kind == .c2paCredentials })
        #expect(report.signals.contains { $0.kind == .aiGenerated })

        // 2. End-to-end in-place fake redaction scrub preserves file existence & removes hidden text
        let pdfFile = tmp.appendingPathComponent("redacted_test.pdf")
        let content = "BT /F1 12 Tf 48 540 Td (TOP SECRET: 42-991) Tj ET\n0 0 0 rg 44 535 180 18 re f\n"
        let contentBytes = Array(content.utf8)
        let objs: [(Int, String)] = [
            (1, "<</Type/Catalog/Pages 2 0 R>>"),
            (2, "<</Type/Pages/Kids[3 0 R]/Count 1>>"),
            (3, "<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>"),
            (4, "<</Length \(contentBytes.count)>>stream\n\(content)\nendstream"),
            (5, "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"),
        ]
        var pdf = "%PDF-1.6\n"
        var offsets: [Int: Int] = [:]
        for (n, body) in objs {
            offsets[n] = pdf.utf8.count
            pdf += "\(n) 0 obj\n\(body)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 6\n0000000000 65535 f \n"
        for n in 1...5 { pdf += String(format: "%010d 00000 n \n", offsets[n]!) }
        pdf += "trailer\n<</Size 6/Root 1 0 R>>\nstartxref\n\(xref)\n%%EOF\n"
        try Data(pdf.utf8).write(to: pdfFile)

        #expect(FakeRedactionDetector.detect(in: pdfFile).count == 1)
        let scrubbed = try FakeRedactionDetector.scrubFakeRedactionsInPlace(at: pdfFile)
        #expect(scrubbed)
        #expect(FakeRedactionDetector.detect(in: pdfFile).isEmpty)
        let afterText = PDFDocument(url: pdfFile)?.page(at: 0)?.string ?? ""
        #expect(!afterText.contains("42-991"))
    }
}
