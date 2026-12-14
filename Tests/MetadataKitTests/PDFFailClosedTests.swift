import Foundation
import PDFKit
import Testing
@testable import MetadataKit

@Suite struct PDFFailClosedTests {
    private func encryptedCopy() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("locked.pdf")
        let opened = PDFKit.PDFDocument(url: Support.fixture("PDF.pdf"))
        let source = try #require(opened)
        #expect(source.write(to: url, withOptions: [.ownerPasswordOption: "owner"]))
        #expect(PDFMetadata.info(try [UInt8](Data(contentsOf: url))) == nil)
        return url
    }

    /// Parses for ExifTool and PDFKit, but its trailer claims more objects than the native parser accepts.
    private func unparseableCopy() throws -> URL {
        let url = try Support.copy("PDF.pdf", as: "oversized.pdf")
        var bytes = try [UInt8](Data(contentsOf: url))
        let needle = Array("/Size 15".utf8)
        let at = try #require(PDFFile.find(needle, in: bytes, from: 0, limit: bytes.count))
        bytes.replaceSubrange(at..<(at + needle.count), with: Array("/Size 3000000".utf8))
        try Data(bytes).write(to: url)
        #expect((try? PDFFile(bytes: bytes)) == nil)
        #expect(PDFKit.PDFDocument(url: url)?.pageCount == 1)
        return url
    }

    private func expectRefused(_ url: URL, _ changes: Changes, with expected: MetadataError) async throws {
        let before = try Data(contentsOf: url)
        await #expect(throws: expected) {
            try await MetadataFile.save(url, changes, exiftool: Support.exiftool)
        }
        #expect(try Data(contentsOf: url) == before, "the file must be left as it was")
    }

    @Test func removingFromAnEncryptedPDFFailsClosed() async throws {
        let url = try encryptedCopy()
        try await expectRefused(url, Changes(deletions: [FieldID(group: "PDF", name: "Producer")]), with: .encryptedPDF)
        try await expectRefused(url, Changes(edits: [FieldID(group: "PDF", name: "Producer"): ""]), with: .encryptedPDF)
        try await expectRefused(url, Changes(deletions: [FieldID(group: "XMP", name: "all")]), with: .encryptedPDF)
    }

    @Test func removingFromAPDFTheNativeWriterCannotParseFailsClosed() async throws {
        let url = try unparseableCopy()
        try await expectRefused(url, Changes(deletions: [FieldID(group: "PDF", name: "Creator")]), with: .pdfRemovalUnverifiable)
        try await expectRefused(url, Changes(edits: [FieldID(group: "PDF", name: "Creator"): ""]), with: .pdfRemovalUnverifiable)
    }

    @Test func addingToAPDFTheNativeWriterCannotParseStillWorks() async throws {
        let url = try unparseableCopy()
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "PDF", name: "Title"): "Kept"]), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "PDF") == "Kept")
    }
}
