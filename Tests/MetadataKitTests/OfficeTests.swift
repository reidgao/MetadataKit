import Foundation
import Testing
@testable import MetadataKit

@Suite struct OOXMLTests {
    @Test func readsProperties() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        #expect(Support.value(s, "Title") == "The document title")
        #expect(Support.value(s, "Author") == "Author: Jeff")
        #expect(Support.value(s, "Keywords") == "keyword 1, keyword 2, keyword 3")
        #expect(Support.value(s, "Company") == "Company - ExifTool")
        #expect(Support.value(s, "CreateDate")?.hasPrefix("2009-10-2") == true)
    }

    @Test func editsLeaveEverythingElseUntouched() async throws {
        let url = try Support.copy("OOXML.docx")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(
            url,
            changes: [
                FieldID(group: "Document", name: "Title"): "新标题 & <b>",
                FieldID(group: "Document", name: "Company"): "",
                FieldID(group: "Document", name: "Manager"): "Boss",
                FieldID(group: "Document", name: "CreateDate"): "2020-05-06 07:08:09",
            ], exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))

        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title") == "新标题 & <b>")
        #expect(Support.value(s, "Company") == "")
        #expect(Support.value(s, "Manager") == "Boss")
        #expect(Support.value(s, "CreateDate") == "2020-05-06 07:08:09")
        #expect(Support.value(s, "Author") == "Author: Jeff")

        let a = try ZipArchive(bytes: before), b = try ZipArchive(bytes: after)
        #expect(a.entries.map(\.name) == b.entries.map(\.name))
        for e in a.entries where !e.name.hasPrefix("docProps/") {
            let f = b.entry(named: e.name)!
            #expect(rawRegion(before, e) == rawRegion(after, f), "\(e.name) changed")
            #expect(e.record.dropLast(0).prefix(42) == f.record.prefix(42))
        }

        let tool = try await Support.exiftool.read(url)
        #expect(tool.contains { $0.id.name == "Title" && $0.value == "新标题 & <b>" })
    }

    @Test func xmlOutsideEditedElementsIsByteIdentical() throws {
        let url = Support.fixture("OOXML.docx")
        let bytes = try [UInt8](Data(contentsOf: url))
        let zip = try ZipArchive(bytes: bytes)
        let old = String(decoding: try zip.read("docProps/core.xml")!, as: UTF8.self)
        let out = try OOXML.write(bytes, changes: [OfficeChange(group: "Summary", name: "Title", value: "X")])
        let new = String(decoding: try ZipArchive(bytes: out).read("docProps/core.xml")!, as: UTF8.self)
        let re = try NSRegularExpression(pattern: "<dc:title>.*?</dc:title>")
        let strip = { (s: String) in re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "") }
        #expect(strip(old) == strip(new))
    }

    @Test func createsMissingParts() throws {
        let bytes = try [UInt8](Data(contentsOf: Support.fixture("OOXML.docx")))
        var zip = try ZipArchive(bytes: bytes)
        let rels = String(decoding: try zip.read("_rels/.rels")!, as: UTF8.self)
        let types = String(decoding: try zip.read("[Content_Types].xml")!, as: UTF8.self)
        let stripped = try zip.patched(
            [
                "_rels/.rels": Array(rels.replacingOccurrences(of: #"<Relationship[^>]*docProps/(core|app)\.xml"/>"#, with: "", options: .regularExpression).utf8),
                "[Content_Types].xml": Array(types.replacingOccurrences(of: #"<Override PartName="/docProps/(core|app)\.xml"[^>]*/>"#, with: "", options: .regularExpression).utf8),
            ],
            removing: ["docProps/core.xml", "docProps/app.xml"])
        zip = try ZipArchive(bytes: stripped)
        func value(_ entries: [OfficeEntry], _ name: String) -> String? { entries.first { $0.name == name }?.value }
        #expect(value(try OOXML.read(stripped), "Title") == "")
        let out = try OOXML.write(stripped, changes: [
            OfficeChange(group: "Summary", name: "Title", value: "Hello"),
            OfficeChange(group: "Document", name: "Company", value: "ACME"),
            OfficeChange(group: "Custom", name: "Project", value: "X"),
        ])
        let read = try OOXML.read(out)
        #expect(value(read, "Title") == "Hello")
        #expect(value(read, "Company") == "ACME")
        #expect(value(read, "Project") == "X")
        let written = try ZipArchive(bytes: out)
        let newRels = String(decoding: try written.read("_rels/.rels")!, as: UTF8.self)
        #expect(!newRels.contains("rIdMeta"))
        let newTypes = String(decoding: try written.read("[Content_Types].xml")!, as: UTF8.self)
        #expect(newTypes.components(separatedBy: "/docProps/app.xml").count == 2)
    }

    @Test func unlinkedPartsAreNeverOverwritten() throws {
        let bytes = try [UInt8](Data(contentsOf: Support.fixture("OOXML.docx")))
        let zip = try ZipArchive(bytes: bytes)
        let rels = String(decoding: try zip.read("_rels/.rels")!, as: UTF8.self)
        let unlinked = try zip.patched(["_rels/.rels": Array(rels.replacingOccurrences(of: "extended-properties", with: "unknown").utf8)])
        #expect(throws: MetadataError.self) {
            try OOXML.write(unlinked, changes: [OfficeChange(group: "Document", name: "Company", value: "ACME")])
        }
    }

    @Test func strictDocumentsKeepTheirParts() throws {
        // Convert the fixture's extended and custom properties to ISO 29500 Strict.
        let bytes = try [UInt8](Data(contentsOf: Support.fixture("OOXML.docx")))
        let zip = try ZipArchive(bytes: bytes)
        func swap(_ name: String, _ pairs: [(String, String)]) throws -> [UInt8] {
            var t = String(decoding: try zip.read(name)!, as: UTF8.self)
            for (a, b) in pairs { t = t.replacingOccurrences(of: a, with: b) }
            return Array(t.utf8)
        }
        let strict = try zip.patched([
            "_rels/.rels": try swap("_rels/.rels", [
                ("http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties",
                 "http://purl.oclc.org/ooxml/officeDocument/relationships/extendedProperties"),
                ("http://schemas.openxmlformats.org/officeDocument/2006/relationships/custom-properties",
                 "http://purl.oclc.org/ooxml/officeDocument/relationships/customProperties"),
                ("http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument",
                 "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument"),
            ]),
            "docProps/app.xml": try swap("docProps/app.xml", [
                ("http://schemas.openxmlformats.org/officeDocument/2006/extended-properties", "http://purl.oclc.org/ooxml/officeDocument/extendedProperties"),
                ("http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes", "http://purl.oclc.org/ooxml/officeDocument/docPropsVTypes"),
            ]),
            "docProps/custom.xml": try swap("docProps/custom.xml", [
                ("http://schemas.openxmlformats.org/officeDocument/2006/custom-properties", "http://purl.oclc.org/ooxml/officeDocument/customProperties"),
                ("http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes", "http://purl.oclc.org/ooxml/officeDocument/docPropsVTypes"),
            ]),
        ])
        let before = try OOXML.read(strict)
        #expect(before.first { $0.name == "Pages" }?.value == "1")
        let out = try OOXML.write(strict, changes: [
            OfficeChange(group: "Document", name: "Company", value: "ACME"),
            OfficeChange(group: "Custom", name: "Client", value: "Acme"),
            OfficeChange(group: "Custom", name: "New One", value: "N"),
        ])
        let after = try OOXML.read(out)
        #expect(after.first { $0.name == "Company" }?.value == "ACME")
        #expect(after.first { $0.name == "Pages" }?.value == "1")
        #expect(after.first { $0.name == "TitlesOfParts" }?.value == "The document title")
        #expect(after.first { $0.name == "Client" }?.value == "Acme")
        #expect(after.first { $0.name == "New One" }?.value == "N")
        #expect(after.filter { $0.section == OfficeSection.custom }.count == before.filter { $0.section == OfficeSection.custom }.count + 1)
        let app = String(decoding: try ZipArchive(bytes: out).read("docProps/app.xml")!, as: UTF8.self)
        #expect(!app.contains("schemas.openxmlformats.org/officeDocument/2006/extended-properties"))
    }

    @Test func structuredPropertiesAreNotReplacedWithText() throws {
        let bytes = try [UInt8](Data(contentsOf: Support.fixture("OOXML.docx")))
        #expect(throws: MetadataError.self) {
            try OOXML.write(bytes, changes: [OfficeChange(group: "", name: "TitlesOfParts", value: "x")])
        }
        let out = try OOXML.write(bytes, changes: [OfficeChange(group: "Document", name: "TitlesOfParts", value: nil)])
        #expect(try OOXML.read(out).first { $0.name == "TitlesOfParts" } == nil)
    }

    @Test func addsElementsToMinimalRealDocument() async throws {
        let url = try Support.copy("Real.docx")
        try await MetadataFile.save(
            url, changes: [FieldID(group: "Document", name: "Title"): "Hi", FieldID(group: "Document", name: "Company"): "Co"],
            exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title") == "Hi")
        #expect(Support.value(s, "Company") == "Co")
    }

    private func rawRegion(_ bytes: [UInt8], _ e: ZipArchive.Entry) -> [UInt8] {
        let n = bytes.u16(e.localOffset + 26), m = bytes.u16(e.localOffset + 28)
        return bytes.slice(e.localOffset, 30 + n + m + e.compressedSize)
    }
}

@Suite struct OLETests {
    @Test func propertySetRoundTripsExactly() throws {
        for name in ["FlashPix.ppt", "Plain.doc"] {
            let file = try CompoundFile(bytes: [UInt8](Data(contentsOf: Support.fixture(name))))
            for (key, data) in try file.allStreams() where key.contains("SummaryInformation") {
                #expect(try PropertySet(bytes: data).serialized() == data, "\(name) \(key)")
            }
        }
    }

    @Test func readsProperties() async throws {
        let s = try await MetadataFile.load(Support.fixture("FlashPix.ppt"), exiftool: Support.exiftool)
        #expect(Support.value(s, "Title") == "title")
        #expect(Support.value(s, "Author") == "author")
        #expect(Support.value(s, "Company") == "company")
        #expect(Support.value(s, "Manager") == "manager")
        #expect(Support.value(s, "CreateDate") != "")
    }

    @Test func editsLeaveOtherStreamsUntouched() async throws {
        for name in ["FlashPix.ppt", "Plain.doc"] {
            let url = try Support.copy(name)
            let before = try [UInt8](Data(contentsOf: url))
            try await MetadataFile.save(
                url,
                changes: [
                    FieldID(group: "Document", name: "Title"): "A much longer title than before",
                    FieldID(group: "Document", name: "Author"): "",
                    FieldID(group: "Document", name: "Company"): "ACME",
                    FieldID(group: "Document", name: "ModifyDate"): "2021-02-03 04:05:06",
                ], exiftool: Support.exiftool)
            let after = try [UInt8](Data(contentsOf: url))

            let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
            #expect(Support.value(s, "Title") == "A much longer title than before")
            #expect(Support.value(s, "Author") == "")
            #expect(Support.value(s, "Company") == "ACME")
            #expect(Support.value(s, "ModifyDate") == "2021-02-03 04:05:06")

            let a = try CompoundFile(bytes: before).allStreams(), b = try CompoundFile(bytes: after).allStreams()
            #expect(a.keys == b.keys)
            for (k, v) in a where !k.contains("SummaryInformation") { #expect(b[k] == v, "\(name) \(k) changed") }

            let tool = try await Support.exiftool.read(url)
            #expect(tool.contains { $0.id.name == "Title" && $0.value == "A much longer title than before" })
        }
    }

    @Test func fileDiffIsConfinedToMetadataSectors() async throws {
        let url = try Support.copy("FlashPix.ppt")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(url, changes: Support.change("Title", "changed"), exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))
        #expect(after.count == before.count)
        var changed = 0
        for i in stride(from: 0, to: before.count, by: 512) where before[i..<i + 512] != after[i..<i + 512] { changed += 1 }
        #expect(changed <= 4, "\(changed) sectors changed")
    }

    @Test func growingAcrossTheMiniStreamCutoffStaysValid() async throws {
        let url = try Support.copy("Plain.doc")
        let before = try [UInt8](Data(contentsOf: url))
        let long = String(repeating: "abcdefghij", count: 900)
        try await MetadataFile.save(url, changes: Support.change("Comments", long), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Comments") == long)
        let a = try CompoundFile(bytes: before).allStreams(), b = try CompoundFile(bytes: [UInt8](Data(contentsOf: url))).allStreams()
        for (k, v) in a where !k.contains("SummaryInformation") { #expect(b[k] == v, "\(k) changed") }

        try await MetadataFile.save(url, changes: Support.change("Comments", ""), exiftool: Support.exiftool)
        let s2 = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s2, "Comments") == "")
        let c = try CompoundFile(bytes: [UInt8](Data(contentsOf: url))).allStreams()
        for (k, v) in a where !k.contains("SummaryInformation") { #expect(c[k] == v, "\(k) changed") }
    }

    @Test func refusesTextTheDocumentEncodingCannotHold() async throws {
        let url = try Support.copy("FlashPix.ppt")
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, changes: Support.change("Title", "标题"), exiftool: Support.exiftool)
        }
    }

    @Test func utf8DocumentAcceptsChinese() async throws {
        let url = try Support.copy("Plain.doc", as: "文档.doc")
        try await MetadataFile.save(url, changes: Support.change("Title", "中文标题"), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title") == "中文标题")
    }

    @Test func readsLegacyWordBinaryDopAndZeroEditTime() async throws {
        let s = try await MetadataFile.load(Support.fixture("Plain.doc"), exiftool: Support.exiftool)
        #expect(Support.value(s, "TotalEditTime", group: "Document") == "")
        #expect(Support.value(s, "TotalEditTime", group: "MS-DOC") == "0")
        #expect(Support.value(s, "RevisionNumber", group: "MS-DOC") == "1")
        #expect(Support.value(s, "Pages", group: "MS-DOC") == "1")
        #expect(Support.value(s, "Identification", group: "MS-DOC") == "Word 8.0")
        #expect(Support.value(s, "System", group: "MS-DOC") == "Macintosh")

        let url = try Support.copy("FlashPix.ppt")
        try await MetadataFile.save(url, changes: [FieldID(group: "Document", name: "TotalEditTime"): "0"], exiftool: Support.exiftool)
        let after = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(after, "TotalEditTime", group: "Document") == "0")
        #expect(Support.value(after, "CurrentUser", group: "MS-DOC") == "user name")
    }

    @Test func readsOOXMLMetaGeneratorAndThumbnail() async throws {
        let real = try await MetadataFile.load(Support.fixture("Real.docx"), exiftool: Support.exiftool)
        #expect(Support.value(real, "TotalEditTime", group: "Document") == "")
        #expect(Support.value(real, "Generator", group: "OOXML") == "CocoaOOXMLWriter/2775.2")

        let copy = try Support.copy("Real.docx")
        try await MetadataFile.save(copy, changes: [FieldID(group: "Document", name: "TotalEditTime"): "15"], exiftool: Support.exiftool)
        let updated = try await MetadataFile.load(copy, exiftool: Support.exiftool)
        #expect(Support.value(updated, "TotalEditTime", group: "Document") == "15")

        let ooxmlUrl = Support.fixture("OOXML.docx")
        let ooxml = try await MetadataFile.load(ooxmlUrl, exiftool: Support.exiftool)
        let thumbField = try #require(ooxml.flatMap(\.fields).first { $0.id.name == "Thumbnail" })
        let thumbBytes = await MetadataFile.embeddedImage(ooxmlUrl, field: thumbField, exiftool: Support.exiftool)
        #expect(thumbBytes?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }
}
