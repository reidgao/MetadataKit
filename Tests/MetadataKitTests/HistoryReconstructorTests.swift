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

    @Test func deletionOnlyPDFUpdatePreservesTheRecoverableOriginal() throws {
        var pdf = PDFAssembler()
        pdf.object(1, PDFAssembler.catalog)
        pdf.object(2, PDFAssembler.pages)
        pdf.object(3, PDFAssembler.page)
        pdf.object(4, "<</Author(Draft author)/Title(A note about /Linearized)>>")
        pdf.table(trailer: "/Size 5/Root 1 0 R/Info 4 0 R")
        let original = Data(pdf.bytes.dropLast()) // Through the first %%EOF.

        // Removing the Info object needs a free entry but no new object declarations.
        pdf.table(trailer: "/Size 5/Root 1 0 R % /XRefStm\n", free: [4])
        try expectStillAPDF(pdf.bytes)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(pdf.bytes).write(to: url)

        let result = HistoryReconstructor.inspect(url)
        #expect(result.history?.revisions == 2)
        #expect(result.history?.earlierVersionsRecoverable == true)
        #expect(result.versions.map(\.role) == [.original, .current])
        let first = try #require(result.versions.first)
        #expect(first.author == "Draft author")
        #expect(result.versions.last?.author == nil)
        #expect(try HistoryReconstructor.reconstruct(first, from: url) == original)
    }

    private func hybridPDF(info: Int = 4) -> PDFAssembler {
        var pdf = PDFAssembler()
        pdf.object(1, PDFAssembler.catalog)
        pdf.object(2, PDFAssembler.pages)
        pdf.object(3, PDFAssembler.page)
        pdf.object(4, "<</Title(Draft)>>")
        pdf.object(5, "<</Title(Final)>>")
        let stream = pdf.bytes.count
        pdf.xrefStream(6, trailer: "/Size 7/Root 1 0 R/Info 4 0 R")
        pdf.table(trailer: "/Size 7/Root 1 0 R/Info \(info) 0 R/XRefStm \(stream)")
        return pdf
    }

    @Test func hybridReferencePDFExportedOnceHasSingleRevision() throws {
        let pdf = hybridPDF()
        try expectStillAPDF(pdf.bytes)
        let data = Data(pdf.bytes)
        #expect(PDFHistory.revisionEnds(in: data) == [data.count - 1])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let result = HistoryReconstructor.inspect(url)
        #expect(result.history?.revisions == 1)
        #expect(result.versions.isEmpty)
    }

    @Test func hybridReferencePDFWithSubsequentEditKeepsBothRealRevisions() throws {
        var pdf = hybridPDF()
        let firstEnd = pdf.bytes.count - 1
        pdf.object(4, "<</Title(Revised)>>")
        pdf.table(trailer: "/Size 7/Root 1 0 R/Info 4 0 R")
        try expectStillAPDF(pdf.bytes)
        #expect(PDFHistory.revisionEnds(in: Data(pdf.bytes)) == [firstEnd, pdf.bytes.count - 1])
    }

    @Test func classicTableAndSupplementaryCompressedObjectsAreOneSave() throws {
        var pdf = PDFAssembler()
        pdf.object(1, PDFAssembler.catalog)
        pdf.object(2, PDFAssembler.pages)
        pdf.object(3, PDFAssembler.page)
        pdf.objectStream(5, holding: [(4, "<</Title(Draft)>>")])
        let stream = pdf.bytes.count
        pdf.stream(6, dict: "/Type/XRef/Size 7/Index[4 1]/W[1 1 1]", data: [2, 5, 0])
        pdf.table(trailer: "/Size 7/Root 1 0 R", free: [4])
        pdf.table(trailer: "/Size 7/Root 1 0 R/XRefStm \(stream)")
        try expectStillAPDF(pdf.bytes)
        #expect(PDFHistory.revisionEnds(in: Data(pdf.bytes)) == [pdf.bytes.count - 1])
    }

    @Test func ambiguousCrossReferencesCannotCertifyASingleRevision() throws {
        let original = try Data(contentsOf: Support.fixture("PDF.pdf"))
        let table = "xref\n0 0\ntrailer\n<</Size 10/Root 1 0 R/Prev 100/XRefStm 80>>"
        let data = original + Data("\n\(table)\nstartxref\n\(original.count + 1)\n%%EOF".utf8)
        #expect(PDFHistory.revisionEnds(in: data).isEmpty)
        try expectUnavailableHistory(data)
    }

    @Test func repeatedMarkersAndReplayedTrailersDoNotOpenExtraSnapshots() throws {
        let data = try Data(contentsOf: Support.fixture("Revisions.pdf"))
        let start = try #require(data.range(of: Data("startxref".utf8), options: .backwards))
        for suffix in [Data("\n%%EOF\n%%EOF\n".utf8), Data(data[start.lowerBound...])] {
            #expect(PDFHistory.revisionEnds(in: data + suffix).isEmpty)
            try expectUnavailableHistory(data + suffix)
        }
    }

    private func expectUnavailableHistory(_ data: Data) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let inspected = HistoryReconstructor.inspect(url)
        #expect(inspected.history == nil)
        #expect(inspected.versions.isEmpty)
    }

    @Test func pdfWhitespaceInAnUpdatedObjectHeaderDoesNotHideTheRevision() throws {
        var pdf = PDFAssembler()
        pdf.object(1, PDFAssembler.catalog)
        pdf.object(2, PDFAssembler.pages)
        pdf.object(3, PDFAssembler.page)
        pdf.table(trailer: "/Size 4/Root 1 0 R")
        let firstEnd = pdf.bytes.count - 1
        pdf.object(2, "<</Type/Pages/Kids[3 0 R]/Count 1 % /XRefStm\n>>")
        pdf.table(trailer: "/Size 4/Root 1 0 R")
        var bytes = pdf.bytes
        bytes[firstEnd + 2] = 0 // NUL separates the object number and generation in "2 0 obj".
        try expectStillAPDF(bytes)
        #expect(PDFHistory.revisionEnds(in: Data(bytes)) == [firstEnd, bytes.count - 1])
    }

    @Test func changingTheInfoReferenceIsARevisionEvenWithAnEmptyTable() throws {
        let pdf = hybridPDF(info: 5)
        try expectStillAPDF(pdf.bytes)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(pdf.bytes).write(to: url)
        #expect(HistoryReconstructor.versions(in: url).map(\.title) == ["Draft", "Final"])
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
