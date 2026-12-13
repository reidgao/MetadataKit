import Foundation
import PDFKit
import Testing
@testable import MetadataKit

@Suite struct HistoryReconstructorTests {
    // MARK: - PDF reconstruction & diff

    @Test func pdfComparisonUsesBothRequestedBoundariesAndTheSamePageMapping() throws {
        let url = Support.fixture("Revisions.pdf")
        let versions = HistoryReconstructor.versions(in: url)
        let start = try #require(versions.first)
        let midpoint = try #require(versions.dropFirst().first)
        let pair = try #require(try HistoryReconstructor.comparePDF(in: url, from: start, to: midpoint))
        let first = try HistoryReconstructor.reconstruct(start, from: url)
        let second = try HistoryReconstructor.reconstruct(midpoint, from: url)
        #expect(pair.before == first && pair.after == second)
        #expect(pair.diff == HistoryReconstructor.diffPDF(from: first, to: second))
        #expect(try HistoryReconstructor.comparePDF(in: url, from: midpoint, to: start) == nil)
        #expect(try HistoryReconstructor.comparePDF(in: url, from: start, to: start) == nil)
    }

    @Test func linePairingFollowsUnchangedAnchorsAcrossMultipleEdits() {
        let before = ["Start", "Price", "Freight", "Tax", "Subtotal", "Due date", "End"]
        let after = ["Intro", "Preface", "Start", "Amount", "Shipping", "Tax", "Total", "End", "Signature"]
        let result = PDFHistory.lineChanges(before, after)
        #expect(result.map { $0.0 } == [nil, nil, "Price", "Freight", "Subtotal", "Due date", nil])
        #expect(result.map { $0.1 } == ["Intro", "Preface", "Amount", "Shipping", "Total", nil, "Signature"])
        #expect(PDFHistory.lineChanges(after, after).isEmpty)
    }

    @Test func pdfReconstructsEarlierRevisionAndDiffsChanges() throws {
        let url = Support.fixture("Edited.pdf")
        let versions = HistoryReconstructor.versions(in: url)
        #expect(versions.count == 2)
        #expect(versions[0].role == .original)
        #expect(versions[0].index == 1)
        #expect(versions[0].title == "Draft invoice")
        #expect(versions[1].role == .current)
        #expect(versions[1].title == "Final invoice")
        #expect(versions[1].changeCount > 0)

        let v1Data = try HistoryReconstructor.reconstruct(versions[0], from: url)
        let v2Data = try HistoryReconstructor.reconstruct(versions[1], from: url)
        #expect(v1Data.count < v2Data.count)

        let v1Doc = try #require(PDFDocument(data: v1Data))
        #expect(v1Doc.page(at: 0)?.string?.contains("Total: 1,000 USD") == true)
        #expect(v1Doc.page(at: 0)?.string?.contains("Total: 10,000 USD") == false)

        let diff = try #require(HistoryReconstructor.diffPDF(from: v1Data, to: v2Data))
        #expect(diff.changedPages.contains(1))
        let amount = try #require(diff.changes.first { $0.kind == .formField && $0.place == "Amount" })
        #expect(diff.changePages[amount.id] == 1)
        #expect(diff.propertyDiffs.contains { $0.key == "Title" && $0.before == "Draft invoice" && $0.after == "Final invoice" })
        #expect(diff.changes.contains { $0.kind == .text && $0.before == "Total: 1,000 USD" && $0.after == "Total: 10,000 USD" })
        #expect(diff.changes.contains { $0.kind == .formField && $0.place == "Amount" && $0.before == "1000" && $0.after == "10000" })
    }

    @Test func multiRevisionPDFReconstructsEveryIntermediateVersion() throws {
        let url = Support.fixture("Revisions.pdf")
        let versions = HistoryReconstructor.versions(in: url)
        #expect(versions.count == 3)
        #expect(versions.map(\.author) == ["Orphan Author", "Middle Author", "Latest Author"])
        #expect(versions.map(\.role) == [.original, .revision, .current])

        let v1 = try HistoryReconstructor.reconstruct(versions[0], from: url)
        let v2 = try HistoryReconstructor.reconstruct(versions[1], from: url)
        let v3 = try HistoryReconstructor.reconstruct(versions[2], from: url)
        let d1 = try #require(PDFDocument(data: v1))
        let d2 = try #require(PDFDocument(data: v2))
        let d3 = try #require(PDFDocument(data: v3))
        #expect(d1.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String == "Orphan Author")
        #expect(d2.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String == "Middle Author")
        #expect(d3.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String == "Latest Author")
    }

    @Test func singleRevisionPDFHasNoReconstructableHistory() {
        #expect(HistoryReconstructor.versions(in: Support.fixture("PDF.pdf")).isEmpty)
    }

    @Test func hybridReferencePDFExportedOnceHasSingleRevision() throws {
        // Simulates Microsoft Word / Office ISO 32000-1 §7.5.8.4 hybrid-reference trailer (`xref 0 0` + `/XRefStm`).
        var data = try Data(contentsOf: Support.fixture("PDF.pdf"))
        let hybridTrailer = """
            \nxref
            0 0
            trailer
            <</Size 10/Root 1 0 R/Prev 100/XRefStm 80>>
            startxref
            \(data.count + 1)
            %%EOF
            """
        data.append(Data(hybridTrailer.utf8))

        let ends = PDFHistory.revisionEnds(in: data)
        #expect(ends.count == 1)
        #expect(ends[0] == data.count)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data.write(to: tmp)
        #expect(HistoryReconstructor.versions(in: tmp).isEmpty)
    }

    @Test func hybridReferencePDFWithSubsequentEditKeepsBothRealRevisions() throws {
        // Hybrid Word export (2 %%EOF for rev 1) followed by a genuine incremental update (rev 2).
        let edited = try Data(contentsOf: Support.fixture("Edited.pdf"))
        let origEnds = PDFHistory.revisionEnds(in: edited)
        #expect(origEnds.count == 2)
        let rev1 = edited.prefix(origEnds[0])
        let rev2Delta = edited.dropFirst(origEnds[0])
        let hybridCompanion = Data("\nxref\n0 0\ntrailer\n<</Size 10/Root 1 0 R/Prev 100/XRefStm 80>>\nstartxref\n\(rev1.count + 1)\n%%EOF".utf8)
        let combined = Data(rev1) + hybridCompanion + Data(rev2Delta)

        let ends = PDFHistory.revisionEnds(in: combined)
        #expect(ends.count == 2)
        #expect(ends[0] == rev1.count + hybridCompanion.count)
        #expect(ends[1] == origEnds[1] + hybridCompanion.count)
    }

    // MARK: - Word reconstruction & diff

    @Test func wordReconstructsOriginalPreEditCopyAndComputesParagraphDiff() throws {
        let url = Support.fixture("Tracked.docx")
        let versions = HistoryReconstructor.versions(in: url)
        #expect(versions.count >= 2)
        let original = try #require(versions.first)
        let current = try #require(versions.last)
        #expect(original.role == .original)
        #expect(current.role == .current)

        // Reconstruct original pre-edit copy
        let originalData = try HistoryReconstructor.reconstruct(original, from: url)
        let origZip = try ZipArchive(bytes: [UInt8](originalData))
        let origXML = try String(decoding: origZip.read("word/document.xml") ?? [], as: UTF8.self)
        #expect(origXML.contains("1,000"))
        #expect(!origXML.contains("10,000"))
        #expect(!origXML.contains("Late fees apply."))
        #expect(!origXML.contains("w:del"))
        #expect(!origXML.contains("w:ins"))
        #expect(!origXML.contains("w:delText"))
        #expect(origZip.entry(named: "word/comments.xml") == nil)

        // Untouched parts remain byte-identical
        let sourceZip = try ZipArchive(bytes: [UInt8](Data(contentsOf: url)))
        #expect(try origZip.read("docProps/core.xml") == sourceZip.read("docProps/core.xml"))

        // Reconstruct current clean copy
        let currentData = try HistoryReconstructor.reconstruct(current, from: url)
        let curZip = try ZipArchive(bytes: [UInt8](currentData))
        let curXML = try String(decoding: curZip.read("word/document.xml") ?? [], as: UTF8.self)
        #expect(curXML.contains("10,000"))
        #expect(!curXML.contains("1,000<"))
        #expect(curXML.contains("Late fees apply."))

        // Paragraph-level diff clearly identifies removed & added spans plus comments
        let diff = try #require(HistoryReconstructor.diffWord(url: url, from: original, to: current))
        #expect(diff.changedParagraphCount >= 1)
        #expect(diff.deletionCount >= 1)
        #expect(diff.insertionCount >= 1)
        #expect(diff.commentCount >= 1)
        #expect(diff.paragraphs.contains { p in
            p.segments.contains { $0.kind == .removed && $0.text.contains("1,000") }
                && p.segments.contains { $0.kind == .added && $0.text.contains("10,000") }
        })
        #expect(diff.paragraphs.contains { p in
            p.segments.contains { $0.kind == .added && $0.text.contains("Late fees apply.") }
        })
    }

    @Test func wordWithoutTrackedChangesHasNoReconstructableHistory() {
        #expect(HistoryReconstructor.versions(in: Support.fixture("OOXML.docx")).isEmpty)
    }
}
