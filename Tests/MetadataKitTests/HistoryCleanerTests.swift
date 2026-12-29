import Foundation
import PDFKit
import Testing
@testable import MetadataKit

/// Removing history leaves the current document exactly as it shows, and nothing of what came before.
@Suite struct HistoryCleanerTests {
    private static func text(_ zip: ZipArchive, _ name: String) throws -> String {
        try String(decoding: zip.read(name) ?? [], as: UTF8.self)
    }

    private static func contains(_ bytes: [UInt8], _ text: String) -> Bool {
        Data(bytes).range(of: Data(text.utf8)) != nil
    }

    @Test func pdfKeepsTheCurrentVersionOnly() throws {
        let original = try [UInt8](Data(contentsOf: Support.fixture("Edited.pdf")))
        let cleaned = try #require(try HistoryCleaner.clean(original, pathExtension: "pdf"))
        #expect(PDFHistory.revisionEnds(in: Data(cleaned)).count == 1)
        #expect(!Self.contains(cleaned, "Total: 1,000"), "the earlier page text is gone")
        #expect(!Self.contains(cleaned, "Draft invoice") && !Self.contains(cleaned, "Writer 1.0"))
        #expect(Self.contains(cleaned, "Final invoice"))
        let document = try #require(PDFDocument(data: Data(cleaned)))
        #expect(document.page(at: 0)?.string?.contains("Total: 10,000 USD") == true)
        #expect(document.page(at: 0)?.annotations.contains { $0.widgetStringValue == "10000" } == true)
        #expect(document.page(at: 0)?.annotations.contains { $0.contents == "Changed per phone call" } == true, "current comments stay")
    }

    @Test func pdfDropsValuesNothingPointsToAnyMore() throws {
        let original = try [UInt8](Data(contentsOf: Support.fixture("Revisions.pdf")))
        let cleaned = try #require(try HistoryCleaner.clean(original, pathExtension: "pdf"))
        #expect(!Self.contains(cleaned, "Orphan Author") && !Self.contains(cleaned, "Middle Author"))
        #expect(Self.contains(cleaned, "Latest Author"))
    }

    /// Word hides objects from old readers in an object stream; they belong to the current version.
    @Test func editedWordExportKeepsWhatItsObjectStreamHolds() throws {
        var pdf = PDFAssembler.wordExport()
        pdf.object(4, "<</Title(Final)>>")
        pdf.table(trailer: "/Size 8/Root 1 0 R/Info 4 0 R")
        let cleaned = try #require(try HistoryCleaner.clean(pdf.bytes, pathExtension: "pdf"))
        #expect(PDFHistory.revisionEnds(in: Data(cleaned)).count == 1)
        #expect(!Self.contains(cleaned, "Draft") && Self.contains(cleaned, "Final"))
        let document = try #require(PDFDocument(data: Data(cleaned)))
        #expect(document.page(at: 0)?.annotations.map(\.contents) == ["Hidden note"])
    }

    @Test func signedAndEncryptedPDFsAreRefused() throws {
        let signed = try [UInt8](Data(contentsOf: Support.fixture("Signed.pdf")))
        #expect(throws: MetadataError.signedPDF) { try HistoryCleaner.clean(signed, pathExtension: "pdf") }
    }

    @Test func wordAcceptsChangesAndRemovesComments() throws {
        let original = try [UInt8](Data(contentsOf: Support.fixture("Tracked.docx")))
        let cleaned = try #require(try HistoryCleaner.clean(original, pathExtension: "docx"))
        let zip = try ZipArchive(bytes: cleaned)
        let document = try Self.text(zip, "word/document.xml")
        #expect(document.contains("10,000") && !document.contains("1,000<"))
        #expect(document.contains("Late fees apply."))
        #expect(!document.contains("w:ins") && !document.contains("w:del") && !document.contains("commentRange"))
        #expect(zip.entry(named: "word/comments.xml") == nil)
        let rels = try Self.text(zip, "word/_rels/document.xml.rels")
        #expect(!rels.contains("comments.xml"))
        let types = try Self.text(zip, "[Content_Types].xml")
        #expect(!types.contains("comments"))
        let before = try ZipArchive(bytes: original)
        #expect(try zip.read("docProps/core.xml") == before.read("docProps/core.xml"), "other parts stay byte for byte")
    }

    @Test func savingRemovesHistoryAndKeepsTheRest() async throws {
        let url = try Support.copy("Tracked.docx")
        try await MetadataFile.save(url, Changes(removeHistory: true), exiftool: Support.exiftool)
        let history = try #require(ChangeHistory.read(url))
        #expect(history.changes.isEmpty)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Author") == "Jane Roe" && Support.value(s, "LastModifiedBy") == "Bob Li")

        let pdf = try Support.copy("Edited.pdf")
        try await MetadataFile.save(pdf, Changes(edits: [FieldID(group: "PDF", name: "Author"): "J. R."], removeHistory: true),
                                    exiftool: Support.exiftool)
        #expect(ChangeHistory.read(pdf)?.revisions == 1)
        let p = try await MetadataFile.load(pdf, exiftool: Support.exiftool)
        #expect(Support.value(p, "Author", group: "PDF") == "J. R.")
        #expect(Support.value(p, "Title", group: "PDF") == "Final invoice")
    }

    /// Object streams, cross-reference streams, shared and direct values: the rewrite reads the same.
    @Test(arguments: ["XRefStream.pdf", "SharedRef.pdf", "DirectInfo.pdf", "PDF.pdf"])
    func otherPDFsStayTheSame(name: String) async throws {
        let url = try Support.copy(name)
        let before = try await MetadataFile.load(url, exiftool: Support.exiftool).flatMap(\.fields).filter { $0.id.group == "PDF" }
        try await MetadataFile.save(url, Changes(removeHistory: true), exiftool: Support.exiftool)
        let after = try await MetadataFile.load(url, exiftool: Support.exiftool).flatMap(\.fields).filter { $0.id.group == "PDF" }
        #expect(Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0.value) }) == Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0.value) }))
        #expect(PDFHistory.revisionEnds(in: try Data(contentsOf: url)).count == 1)
    }

    @Test func nothingToRemoveChangesNothing() throws {
        let original = try [UInt8](Data(contentsOf: Support.fixture("OOXML.docx")))
        #expect(try HistoryCleaner.clean(original, pathExtension: "docx") == nil)
    }
}
