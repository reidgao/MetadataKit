import Foundation
import Testing
@testable import MetadataKit

@Suite struct FullCoverageTests {
    private func names(_ s: [FieldSection], _ section: String) -> [String] {
        s.first { $0.title == section }?.fields.map(\.id.name) ?? []
    }

    @Test func ooxmlListsStandardExtendedAndCustomProperties() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        #expect(["Title", "RevisionNumber", "Thumbnail"].allSatisfy(names(s, "Summary").contains))
        #expect(["Pages", "Words", "Template", "HyperlinkBase", "TitlesOfParts", "AppVersion"].allSatisfy(names(s, "Document").contains))
        #expect(names(s, "Custom").contains("A Custom Field"))
        #expect(names(s, "Custom").count == 28)
    }

    @Test func ooxmlEditAddDeleteTouchesOnlyPropertyParts() async throws {
        let url = try Support.copy("OOXML.docx")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(
            url,
            Changes(
                edits: [FieldID(group: "Custom", name: "Client"): "Acme", FieldID(group: "Document", name: "Pages"): "9"],
                deletions: [
                    FieldID(group: "Custom", name: "Typist"), FieldID(group: "Summary", name: "Category"),
                    FieldID(group: "Document", name: "TitlesOfParts"), FieldID(group: "Summary", name: "Thumbnail"),
                ],
                additions: [NewField(name: "Reviewer", value: "Zed"), NewField(name: "Language", value: "en-US")]),
            exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))

        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        func v(_ n: String) -> String? { Support.value(s, n) }
        #expect(v("Client") == "Acme")
        #expect(v("Pages") == "9")
        #expect(v("Typist") == nil)
        #expect(v("Category") == "")
        #expect(v("TitlesOfParts") == nil)
        #expect(v("Thumbnail") == nil)
        #expect(v("Reviewer") == "Zed")
        #expect(Support.value(s, "Language", group: "Summary") == "en-US")
        #expect(Support.value(s, "Language", group: "Custom") == "Language")
        #expect(v("Title") == "The document title")
        #expect(v("Project") == "Project")

        let a = try ZipArchive(bytes: before), b = try ZipArchive(bytes: after)
        let touched: Set<String> = ["docProps/core.xml", "docProps/app.xml", "docProps/custom.xml", "_rels/.rels", "docProps/thumbnail.jpeg"]
        for e in a.entries where !touched.contains(e.name) {
            #expect(try a.read(e.name) == b.read(e.name), "\(e.name) changed")
            #expect(b.entry(named: e.name)?.record.prefix(42) == e.record.prefix(42))
        }
        #expect(b.entry(named: "docProps/thumbnail.jpeg") == nil)
        #expect(!String(decoding: try b.read("_rels/.rels")!, as: UTF8.self).contains("thumbnail"))
    }

    @Test func ooxmlCustomTypesKeepTheirType() async throws {
        let url = try Support.copy("OOXML.docx")
        try await MetadataFile.save(url, changes: [FieldID(group: "Custom", name: "Document number"): "36"], exiftool: Support.exiftool)
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, changes: [FieldID(group: "Custom", name: "Document number"): "abc"], exiftool: Support.exiftool)
        }
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Document number") == "36")
        let tool = try await Support.exiftool.read(url)
        #expect(tool.contains { $0.id.name == "DocumentNumber" && $0.value == "36" })
    }

    @Test func oleListsCustomAndStatisticProperties() async throws {
        let s = try await MetadataFile.load(Support.fixture("FlashPix.ppt"), exiftool: Support.exiftool)
        #expect(["Slides", "Bytes", "TitlesOfParts", "HeadingPairs", "CodePage"].allSatisfy(names(s, "Document").contains))
        #expect(["Custom Text", "Custom Number", "Custom Date", "Custom Boolean"].allSatisfy(names(s, "Custom").contains))
        #expect(Support.value(s, "TitlesOfParts") == "Times, Blank Presentation, Title")
    }

    @Test func oleEditAddDeleteKeepsOtherStreams() async throws {
        let url = try Support.copy("FlashPix.ppt")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(
            url,
            Changes(
                edits: [
                    FieldID(group: "Custom", name: "Custom Number"): "43", FieldID(group: "Custom", name: "Custom Boolean"): "false",
                    FieldID(group: "Document", name: "Slides"): "5", FieldID(group: "Document", name: "TotalEditTime"): "12.5",
                ],
                deletions: [FieldID(group: "Custom", name: "Custom Text"), FieldID(group: "Summary", name: "Keywords")],
                additions: [NewField(name: "Reviewer", value: "Zed"), NewField(name: "Language", value: "en")]),
            exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))

        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        func v(_ n: String) -> String? { Support.value(s, n) }
        #expect(v("Custom Number") == "43")
        #expect(v("Custom Boolean") == "false")
        #expect(v("Slides") == "5")
        #expect(v("TotalEditTime") == "12.5")
        #expect(v("Custom Text") == nil)
        #expect(v("Keywords") == "")
        #expect(v("Reviewer") == "Zed")
        #expect(v("Language") == "en")
        #expect(v("Custom Date") != nil)
        #expect(v("TitlesOfParts") == "Times, Blank Presentation, Title")

        let a = try CompoundFile(bytes: before).allStreams(), b = try CompoundFile(bytes: after).allStreams()
        for (k, val) in a where !k.contains("SummaryInformation") { #expect(b[k] == val, "\(k) changed") }
        let tool = try await Support.exiftool.read(url)
        #expect(tool.contains { $0.id.name == "CustomNumber" && $0.value == "43" })
        #expect(!tool.contains { $0.id.name == "CustomText" })
    }

    @Test func oleCreatesTheCustomSectionWhenMissing() async throws {
        let url = try Support.copy("Plain.doc")
        try await MetadataFile.save(url, Changes(additions: [NewField(name: "Project", value: "中文")]), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Project") == "中文")
        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "Custom", name: "Project")]), exiftool: Support.exiftool)
        #expect(Support.value(try await MetadataFile.load(url, exiftool: Support.exiftool), "Project") == nil)
    }

    @Test func exiftoolListsEveryGroupAndDeletesWholeGroups() async throws {
        let url = try Support.copy("ExifTool.jpg")
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        let titles = s.map(\.title)
        #expect(["IFD0", "ExifIFD", "XMP-dc", "IPTC", "File", "System", "Composite"].allSatisfy(titles.contains))
        #expect(s.suffix(2).map(\.title) == ["Composite", "System"])
        #expect(s.first { $0.title == "File" }?.isGroupDeletable == false)
        #expect(s.first { $0.title == "IPTC" }?.isGroupDeletable == true)

        try await MetadataFile.save(
            url, Changes(deletions: [FieldID(group: "IPTC", name: "all")], additions: [NewField(name: "Comment", value: "hello")]),
            exiftool: Support.exiftool)
        let after = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(!after.map(\.title).contains("IPTC"))
        #expect(Support.value(after, "Comment") == "hello")
        #expect(Support.value(after, "Make", group: "IFD0") == "FUJIFILM")
    }

    @Test func exiftoolRejectsUnknownNewTagsWithoutTouchingTheFile() async throws {
        let url = try Support.copy("ExifTool.jpg")
        let before = try Data(contentsOf: url)
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, Changes(additions: [NewField(name: "NotARealTag", value: "x")]), exiftool: Support.exiftool)
        }
        #expect(try Data(contentsOf: url) == before)
    }
}
