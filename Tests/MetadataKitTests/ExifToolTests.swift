import Foundation
import Testing
@testable import MetadataKit

@Suite struct ExifToolTests {
    @Test func pdfShowsEditableCommonFieldsFirst() async throws {
        let s = try await MetadataFile.load(Support.fixture("PDF.pdf"), exiftool: Support.exiftool)
        #expect(s.first?.title == "PDF")
        #expect(s.first?.fields.prefix(4).map(\.id.name) == ["Title", "Author", "Subject", "Keywords"])
        #expect(s.flatMap(\.fields).first { $0.id.name == "Creator" }?.value == "Adobe Photoshop 7.0")
        #expect(s.flatMap(\.fields).first { $0.id.name == "CreateDate" }?.value.hasPrefix("2005-07-18") == true)
        #expect(s.last?.title == "System")
        #expect(s.map(\.title).contains("File"))
        #expect(s.flatMap(\.fields).first { $0.id.name == "FileType" }?.isEditable == false)
        let iptc = try #require(s.first { $0.title == "IPTC" })
        #expect(!iptc.isGroupDeletable && iptc.fields.allSatisfy { !$0.isEditable && !$0.isDeletable })
        #expect(s.first { $0.title == "XMP-dc" }?.fields.first?.isEditable == true)
    }

    @Test func pdfEditLeavesNoTraceAndNoOldValues() async throws {
        let url = try Support.copy("PDF.pdf", as: "说明 文档.pdf")
        try await MetadataFile.save(
            url,
            Changes(edits: [
                FieldID(group: "PDF", name: "Title"): "中文标题",
                FieldID(group: "PDF", name: "Keywords"): "a, b",
                FieldID(group: "PDF", name: "Creator"): "",
            ]),
            exiftool: Support.exiftool)
        let before = try [UInt8](Data(contentsOf: Support.fixture("PDF.pdf")))
        let after = try [UInt8](Data(contentsOf: url))
        func count(_ s: String, _ b: [UInt8]) -> Int {
            var n = 0, from = 0
            while let k = PDFFile.find(Array(s.utf8), in: b, from: from, limit: b.count) { n += 1; from = k + 1 }
            return n
        }
        #expect(count("ExifTool", after) == count("ExifTool", before))
        #expect(count("(Adobe Photoshop 7.0)", before) == 1)
        #expect(count("(Adobe Photoshop 7.0)", after) == 0)

        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "PDF") == "中文标题")
        #expect(Support.value(s, "Keywords", group: "PDF") == "a, b")
        #expect(Support.value(s, "Creator", group: "PDF") == "")
        #expect(Support.value(s, "Producer", group: "PDF") == "Adobe Photoshop for Macintosh")
        #expect(Support.value(s, "CreateDate", group: "PDF")?.hasPrefix("2005-07-18 14:30:45") == true)
    }

    @Test func jpegEditChangesNothingButMetadata() async throws {
        let url = try Support.copy("ExifTool.jpg")
        try await MetadataFile.save(
            url,
            changes: [
                FieldID(group: "XMP-dc", name: "Title"): "标题",
                FieldID(group: "IFD0", name: "Artist"): "",
            ], exiftool: Support.exiftool)

        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "XMP-dc") == "标题")
        #expect(Support.value(s, "Artist", group: "IFD0") == nil)

        #expect(try await stripped(Support.fixture("ExifTool.jpg")) == stripped(url))
    }

    @Test func rejectsTagsTheFormatCannotHold() async throws {
        let url = try Support.copy("PDF.pdf")
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, changes: [FieldID(group: "EXIF", name: "Artist"): "x"], exiftool: Support.exiftool)
        }
    }

    private func stripped(_ url: URL) async throws -> Data {
        let copy = try Support.copy(url.lastPathComponent)
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: url, to: copy)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [Support.exiftoolScript.path, "-all=", "-overwrite_original", copy.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return try Data(contentsOf: copy)
    }
}
