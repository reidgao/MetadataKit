import Darwin
import Foundation
import PDFKit
import Testing
@testable import MetadataKit

private func contains(_ s: String, _ url: URL) throws -> Bool {
    let b = try [UInt8](Data(contentsOf: url))
    return PDFFile.find(Array(s.utf8), in: b, from: 0, limit: b.count) != nil
}

/// Every decompressed stream of a PDF, so values hidden in object streams can be searched.
private func decodedStreams(_ url: URL) throws -> [String] {
    let doc = try PDFFile(bytes: [UInt8](Data(contentsOf: url)))
    var out: [String] = []
    var k = 0
    while let start = PDFFile.find(Array(" obj".utf8), in: doc.bytes, from: k, limit: doc.bytes.count) {
        var head = start
        while head > 0, doc.bytes[head - 1] != 10, doc.bytes[head - 1] != 13 { head -= 1 }
        if let obj = try? doc.parseObject(at: head), let range = obj.stream, let dict = obj.value.dict,
           let data = try? doc.decode(Array(doc.bytes[range]), dict: dict) {
            out.append(String(decoding: data, as: UTF8.self))
        }
        k = start + 4
    }
    return out
}

@Suite struct PDFRegressionTests {
    @Test func compressedInfoLeavesNoOldValue() async throws {
        let url = try Support.copy("XRefStream.pdf")
        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "PDF", name: "Author")]), exiftool: Support.exiftool)
        #expect(try decodedStreams(url).allSatisfy { !$0.contains("Jane Roe") })
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "PDF") == "Stream Title")
        #expect(Support.value(s, "Author", group: "PDF") == "")
        #expect(PDFKit.PDFDocument(url: url)?.pageCount == 1)
    }

    @Test func signedPDFsAreReadOnly() async throws {
        let url = try Support.copy("Signed.pdf")
        let before = try Data(contentsOf: url)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(s.filter { $0.title != "System" && $0.title != "XAttr" }.flatMap(\.fields).allSatisfy { !$0.isEditable && !$0.isDeletable })
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, Changes(edits: [FieldID(group: "PDF", name: "Title"): "x"]), exiftool: Support.exiftool)
        }
        #expect(try Data(contentsOf: url) == before)
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "System", name: "FileModifyDate"): "2020-01-01 00:00:00"]), exiftool: Support.exiftool)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func earlierRevisionsAndOrphanedInfoAreCleared() async throws {
        let url = try Support.copy("Revisions.pdf")
        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "PDF", name: "Author")]), exiftool: Support.exiftool)
        for old in ["Orphan Author", "Middle Author", "Latest Author"] { #expect(try !contains(old, url), "\(old)") }
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Producer", group: "PDF") == "Third")
        #expect(!s.flatMap(\.fields).contains { $0.id.group == "PDF" && $0.value.contains("Author") })
    }

    @Test func sharedIndirectValuesSurvive() async throws {
        let url = try Support.copy("SharedRef.pdf")
        try await MetadataFile.save(
            url, Changes(deletions: [FieldID(group: "PDF", name: "Title"), FieldID(group: "PDF", name: "Author")]), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Subject", group: "PDF") == "Shared Value")
        #expect(Support.value(s, "Title", group: "PDF") == "")
        #expect(try !contains("Private Author", url))
    }

    @Test func directInfoKeepsItsOtherEntries() async throws {
        let url = try Support.copy("DirectInfo.pdf")
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "PDF", name: "Title"): "New"]), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "PDF") == "New")
        #expect(Support.value(s, "Author", group: "PDF") == "Direct Author")
        #expect(try !contains("Direct Title", url))
    }

    @Test func malformedPDFsDoNotCrash() async throws {
        let url = try Support.copy("Malformed.pdf")
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(s.contains { $0.title == "PDF" })
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "PDF", name: "Title"): "Fixed"]), exiftool: Support.exiftool)
        #expect(Support.value(try await MetadataFile.load(url, exiftool: Support.exiftool), "Title", group: "PDF") == "Fixed")
    }
}

@Suite struct OfficeRegressionTests {
    @Test func embeddedObjectsKeepTheirOwnProperties() async throws {
        let url = try Support.copy("Embedded.doc")
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Author") == "Real Document Author")
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "Summary", name: "Author"): "Changed"]), exiftool: Support.exiftool)
        let file = try CompoundFile(bytes: [UInt8](Data(contentsOf: url)))
        let streams = try file.allStreams()
        let embedded = try PropertySet(bytes: streams["3:\u{05}SummaryInformation"]!)
        #expect(embedded.describe(0, embedded.property(0, 4)!).text == "Embedded Object Author")
        let real = try PropertySet(bytes: streams["4:\u{05}SummaryInformation"]!)
        #expect(real.describe(0, real.property(0, 4)!).text == "Changed")
    }

    @Test func outOfRangeDatesAreRejected() async throws {
        for (name, value) in [("CreateDate", "1500-01-01"), ("TotalEditTime", "1e20"), ("TotalEditTime", "-5")] {
            let url = try Support.copy("Plain.doc")
            await #expect(throws: MetadataError.self, "\(name)=\(value)") {
                try await MetadataFile.save(url, Changes(edits: [FieldID(group: "Summary", name: name): value]), exiftool: Support.exiftool)
            }
        }
    }

    @Test func codePageCannotBeChanged() async throws {
        let url = try Support.copy("Plain.doc")
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, Changes(additions: [NewField(name: "CodePage", value: "1252")]), exiftool: Support.exiftool)
        }
    }
}

@Suite struct EditorRegressionTests {
    @Test func userToolkitEditsStick() async throws {
        let url = try Support.copy("ExifTool.jpg")
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "XMP-x", name: "XMPToolkit"): "MyToolkit"]), exiftool: Support.exiftool)
        #expect(Support.value(try await MetadataFile.load(url, exiftool: Support.exiftool), "XMPToolkit", group: "XMP-x") == "MyToolkit")
    }

    @Test func creationDateSurvivesAnEarlierModificationDate() async throws {
        let url = try Support.copy("ExifTool.jpg")
        try await MetadataFile.save(
            url,
            Changes(edits: [
                FieldID(group: "System", name: "FileCreateDate"): "2020-01-01 00:00:00",
                FieldID(group: "System", name: "FileModifyDate"): "2010-01-01 00:00:00",
            ]),
            exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "FileCreateDate", group: "System") == "2020-01-01 00:00:00")
        #expect(Support.value(s, "FileModifyDate", group: "System") == "2010-01-01 00:00:00")
    }

    @Test func imageStructureGroupsAreProtected() async throws {
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        for section in s where ExifTool.isStructural(section.title) {
            #expect(!section.isGroupDeletable, "\(section.title)")
            #expect(section.fields.allSatisfy { !$0.isEditable && !$0.isDeletable })
        }
        #expect(s.contains { ExifTool.isStructural($0.title) })
    }

    @Test func pickerDatesKeepTheirOffset() {
        let text = "2005-07-18 14:30:45-04:00"
        let zone = DateText.zone(of: text)!
        #expect(zone.secondsFromGMT() == -4 * 3600)
        let d = DateText.parse(text)!
        #expect(DateText.display(d, in: zone) + DateText.zoneSuffix(text) == text)
        #expect(DateText.zone(of: "2005-07-18 14:30:45") == nil)
        #expect(DateText.zone(of: "2005-07-18 14:30:45Z")?.secondsFromGMT() == 0)
    }
}
