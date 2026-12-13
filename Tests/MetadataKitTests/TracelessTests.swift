import Darwin
import Foundation
import PDFKit
import Testing
@testable import MetadataKit

private func count(_ s: String, _ b: [UInt8]) -> Int {
    var n = 0, from = 0
    while let k = PDFFile.find(Array(s.utf8), in: b, from: from, limit: b.count) {
        n += 1
        from = k + 1
    }
    return n
}

private func pdfKitTitle(_ url: URL) -> String? {
    PDFKit.PDFDocument(url: url)?.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
}

@Suite struct PDFWriterTests {
    @Test func shorterInfoIsRewrittenInPlace() async throws {
        let url = try Support.copy("PDF.pdf")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "PDF", name: "Creator")]), exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))
        #expect(after.count == before.count)
        #expect(count("%%EOF", after) == count("%%EOF", before))
        #expect(count("(Adobe Photoshop 7.0)", after) == 0)
        let info = try #require(try PDFFile(bytes: before).object(4))
        let changed = zip(before, after).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        #expect(changed.allSatisfy { info.body.contains($0) }, "only the Info object changes")
        let text = String(decoding: after[info.body], as: UTF8.self)
        #expect(text.hasPrefix("\r<<\r/CreationDate (D:20050718143045-04'00')\r/ModDate"), "untouched entries keep their layout")

        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Creator", group: "PDF") == "")
        #expect(Support.value(s, "Producer", group: "PDF") == "Adobe Photoshop for Macintosh")
        #expect(PDFKit.PDFDocument(url: url)?.pageCount == 1)
    }

    @Test func longerInfoAppendsAPlainUpdateAndBlanksTheOldOne() async throws {
        let url = try Support.copy("PDF.pdf")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(
            url, Changes(edits: [FieldID(group: "PDF", name: "Title"): String(repeating: "Long title ", count: 20)]),
            exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))
        #expect(count("%%EOF", after) == count("%%EOF", before) + 1)
        #expect(count("ExifTool", after) == count("ExifTool", before))
        #expect(count("(Adobe Photoshop 7.0)", after) == 1, "the value moves to the new Info object")
        #expect(pdfKitTitle(url) == String(repeating: "Long title ", count: 20))
        let file = try PDFFile(bytes: after)
        #expect(try file.value(4)?.dict?["Creator"] == .string(Array("Adobe Photoshop 7.0".utf8)))
    }

    @Test func xrefStreamAndCompressedInfo() async throws {
        let url = try Support.copy("XRefStream.pdf")
        let s0 = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s0, "Title", group: "PDF") == "Stream Title")
        #expect(s0.flatMap(\.fields).first { $0.id.name == "Custom_Key" }?.isEditable == true)

        try await MetadataFile.save(
            url,
            Changes(
                edits: [FieldID(group: "PDF", name: "Title"): "新标题", FieldID(group: "PDF", name: "Custom_Key"): "changed"],
                deletions: [FieldID(group: "PDF", name: "Author")],
                additions: [NewField(name: "Company", value: "ACME")]),
            exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "PDF") == "新标题")
        #expect(Support.value(s, "Custom_Key", group: "PDF") == "changed")
        #expect(Support.value(s, "Author", group: "PDF") == "")
        #expect(Support.value(s, "Company", group: "PDF") == "ACME")
        #expect(Support.value(s, "CreateDate", group: "PDF")?.hasPrefix("2020-01-02 03:04:05") == true)
        #expect(pdfKitTitle(url) == "新标题")
        #expect(PDFKit.PDFDocument(url: url)?.pageCount == 1)
        #expect(try PDFFile(bytes: [UInt8](Data(contentsOf: url))).usesXRefStreams)
    }

    @Test func clearingInfoKeepsTheFileSize() async throws {
        let url = try Support.copy("PDF.pdf")
        let size = try FileAttributes.times(url).size
        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "PDF", name: "all")]), exiftool: Support.exiftool)
        #expect(try FileAttributes.times(url).size == size)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Producer", group: "PDF") == "")
        #expect(Support.value(s, "CreateDate", group: "PDF") == "")
    }

    @Test func xmpIsReplacedInsideItsPaddingAndKeepsTheToolkit() async throws {
        let url = try Support.copy("PDF.pdf")
        let before = try [UInt8](Data(contentsOf: url))
        try await MetadataFile.save(
            url, Changes(edits: [FieldID(group: "XMP-dc", name: "Title"): "XMP 标题"]), exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))
        #expect(after.count == before.count)
        #expect(count("ExifTool", after) == count("ExifTool", before))
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "XMP-dc") == "XMP 标题")
        #expect(Support.value(s, "XMPToolkit", group: "XMP-x") == "XMP toolkit 2.8.2-33, framework 1.5")
        #expect(Support.value(s, "City", group: "XMP-photoshop") == "Kingston")
    }

    @Test func encryptedPDFFallsBackToExifToolWithoutMarkers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("locked.pdf")
        let opened = PDFKit.PDFDocument(url: Support.fixture("PDF.pdf"))
        let source = try #require(opened)
        #expect(source.write(to: url, withOptions: [.ownerPasswordOption: "owner"]))
        #expect(PDFMetadata.info(try [UInt8](Data(contentsOf: url))) == nil)

        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "PDF", name: "Title"): "Locked"]), exiftool: Support.exiftool)
        let after = try [UInt8](Data(contentsOf: url))
        #expect(count("ExifTool", after) == 0)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "PDF") == "Locked")
        #expect(PDFKit.PDFDocument(url: url)?.pageCount == 1)
    }

    @Test func spliceKeepsLayout() throws {
        let src = Array("<<\r/A (1)\r/B 2\r/C/Name\r>>".utf8)
        var p = PDFParser(src)
        let dict = try p.dictionary()
        var entries = dict.entries
        entries.removeAll { $0.key == "B" }
        entries[1].rawValue = Array("/Other".utf8)
        entries.append(.init(key: "D", value: .number("4"), rawKey: Array("/D".utf8), rawValue: Array("4".utf8)))
        #expect(String(decoding: PDFWriter.splice(src, original: dict, entries: entries), as: UTF8.self) == "<<\r/A (1)\r/C/Other\r/D 4\r>>")

        let tight = Array("<</A(1)/B 2>>".utf8)
        var q = PDFParser(tight)
        let d2 = try q.dictionary()
        var e2 = d2.entries
        e2[1].rawValue = Array("3".utf8)
        e2.append(.init(key: "C", value: .number("5"), rawKey: Array("/C".utf8), rawValue: Array("5".utf8)))
        #expect(String(decoding: PDFWriter.splice(tight, original: d2, entries: e2), as: UTF8.self) == "<</A(1)/B 3/C 5>>")
    }

    @Test func pdfDates() {
        #expect(PDFMetadata.pdfDate("2005-07-18 14:30:45-04:00") == "D:20050718143045-04'00'")
        #expect(PDFMetadata.pdfDate("2005:07:18 14:30:45Z") == "D:20050718143045Z")
        #expect(PDFMetadata.pdfDate("2005-07-18") == "D:20050718")
        #expect(PDFMetadata.pdfDate("yesterday") == nil)
        #expect(PDFMetadata.tagName(forKey: "Custom Key") == "Custom_Key")
        #expect(PDFMetadata.tagName(forKey: "my_key") == "MyKey")
        #expect(PDFMetadata.tagName(forKey: "CreationDate") == "CreateDate")
    }
}

@Suite struct ExifToolTraceTests {
    @Test func xmpToolkitIsPreserved() async throws {
        let url = try Support.copy("ExifTool.jpg")
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "XMP-dc", name: "Title"): "New"]), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "XMP-dc") == "New")
        #expect(Support.value(s, "XMPToolkit", group: "XMP-x") == "Image::ExifTool 4.73")
    }

    @Test func newXMPGetsNoToolkit() async throws {
        let url = try Support.copy("ExifTool.jpg")
        try await Support.exiftool.write(url, arguments: ["-XMP:all="])
        try await MetadataFile.save(url, Changes(additions: [NewField(name: "XMP-dc:Title", value: "Fresh")]), exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "Title", group: "XMP-dc") == "Fresh")
        #expect(Support.value(s, "XMPToolkit", group: "XMP-x") == nil)
    }

    @Test func currentIPTCDigestStaysCurrent() async throws {
        let url = try Support.copy("ExifTool.jpg")
        try await Support.exiftool.write(url, arguments: ["-Photoshop:IPTCDigest=new"])
        let p0 = try await Support.exiftool.fingerprints([url])[0]
        #expect(p0.digest == p0.currentDigest)
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "IPTC", name: "Headline"): "Changed"]), exiftool: Support.exiftool)
        let p1 = try await Support.exiftool.fingerprints([url])[0]
        #expect(p1.currentDigest != p0.currentDigest)
        #expect(p1.digest == p1.currentDigest)
    }

    @Test func staleIPTCDigestIsLeftAlone() async throws {
        let url = try Support.copy("ExifTool.jpg")
        let p0 = try await Support.exiftool.fingerprints([url])[0]
        #expect(p0.digest != p0.currentDigest)
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "IPTC", name: "Headline"): "Changed"]), exiftool: Support.exiftool)
        #expect(try await Support.exiftool.fingerprints([url])[0].digest == p0.digest)
    }

    @Test func tagNamesAreValidated() async throws {
        let url = try Support.copy("ExifTool.jpg")
        for bad in ["-o", "@", "a b", "x=y", "-overwrite_original"] {
            await #expect(throws: MetadataError.self) {
                try await MetadataFile.save(url, Changes(additions: [NewField(name: bad, value: "v")]), exiftool: Support.exiftool)
            }
        }
    }

    @Test func copiesAreListedReadOnly() async throws {
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        let copies = s.flatMap(\.fields).filter { $0.id.copy > 0 }
        #expect(!copies.isEmpty)
        #expect(copies.allSatisfy { !$0.isEditable && !$0.isDeletable })
        #expect(Set(s.flatMap(\.fields).map(\.id)).count == s.flatMap(\.fields).count)
    }
}

@Suite struct FileAttributeTests {
    private func identity(_ url: URL) -> (ino: UInt64, birth: timespec, mtime: timespec) {
        var st = stat()
        stat(url.path, &st)
        return (st.st_ino, st.st_birthtimespec, st.st_mtimespec)
    }

    @Test func savingKeepsIdentityDatesAndAttributes() async throws {
        for name in ["OOXML.docx", "FlashPix.ppt", "PDF.pdf", "ExifTool.jpg"] {
            let url = try Support.copy(name)
            setxattr(url.path, "com.apple.quarantine", "0083;5f000000;Safari;", 21, 0, 0)
            var old = [timespec(tv_sec: 1_500_000_000, tv_nsec: 0), timespec(tv_sec: 1_600_000_000, tv_nsec: 0)]
            utimensat(AT_FDCWD, url.path, &old, 0)
            let before = identity(url)
            let added = try url.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate

            let group = name.hasSuffix(".jpg") ? "XMP-dc" : (name.hasSuffix(".pdf") ? "PDF" : "Summary")
            try await MetadataFile.save(url, Changes(edits: [FieldID(group: group, name: "Title"): "T"]), exiftool: Support.exiftool)

            let after = identity(url)
            #expect(after.ino == before.ino, "\(name)")
            #expect(after.mtime.tv_sec == 1_600_000_000, "\(name)")
            #expect(after.birth.tv_sec == before.birth.tv_sec, "\(name)")
            #expect(try FileAttributes.xattrNames(url.path) == ["com.apple.quarantine"], "\(name)")
            #expect(try url.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate == added)
            let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
            #expect(Support.value(s, "Title", group: group) == "T", "\(name)")
        }
    }

    @Test func systemDatesAndExtendedAttributesAreEditable() async throws {
        let url = try Support.copy("ExifTool.jpg")
        setxattr(url.path, "com.apple.metadata:kMDItemWhereFroms", "x", 1, 0, 0)
        setxattr(url.path, "com.apple.quarantine", "q", 1, 0, 0)
        let s0 = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(s0.first { $0.title == "XAttr" }?.fields.map(\.label).sorted() == ["Quarantine", "WhereFroms"])

        try await MetadataFile.save(
            url,
            Changes(
                edits: [
                    FieldID(group: "System", name: "FileModifyDate"): "2001-02-03 04:05:06",
                    FieldID(group: "System", name: "FileCreateDate"): "2000-01-01 00:00:00",
                ],
                deletions: [FieldID(group: "XAttr", name: "com.apple.metadata:kMDItemWhereFroms")]),
            exiftool: Support.exiftool)
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(Support.value(s, "FileModifyDate", group: "System") == "2001-02-03 04:05:06")
        #expect(Support.value(s, "FileCreateDate", group: "System") == "2000-01-01 00:00:00")
        #expect(try FileAttributes.xattrNames(url.path) == ["com.apple.quarantine"])

        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "XAttr", name: "all")]), exiftool: Support.exiftool)
        #expect(try FileAttributes.xattrNames(url.path) == ["com.apple.quarantine"])
    }
}

@Suite struct ContainerFidelityTests {
    @Test func dataDescriptorsAreKept() async throws {
        let url = try Support.copy("Streamed.docx")
        try await MetadataFile.save(url, Changes(edits: [FieldID(group: "Summary", name: "Title"): "Streamed"]), exiftool: Support.exiftool)
        let zip = try ZipArchive(bytes: [UInt8](Data(contentsOf: url)))
        #expect(zip.entries.allSatisfy { $0.flags & 0x08 != 0 })
        #expect(try OOXML.read(zip.bytes).first { $0.name == "Title" }?.value == "Streamed")
        let tool = try await Support.exiftool.read(url)
        #expect(tool.contains { $0.id.name == "Title" && $0.value == "Streamed" })
    }

    @Test func controlCharactersAreRejected() async throws {
        let url = try Support.copy("OOXML.docx")
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, Changes(edits: [FieldID(group: "Summary", name: "Title"): "a\u{0B}b"]), exiftool: Support.exiftool)
        }
    }

    @Test func unicodeCodePagePropertySets() throws {
        // A SummaryInformation set with CodePage 1200, where VT_LPSTR holds UTF-16LE.
        var section: [UInt8] = []
        var props: [(Int, [UInt8])] = []
        var cp: [UInt8] = []
        cp.append32(0x02); cp.append16(1200); cp.append16(0)
        props.append((1, cp))
        var title: [UInt8] = []
        let units = Array("标题".utf16) + [0]
        title.append32(0x1E); title.append32(units.count * 2)
        for u in units { title.append16(Int(u)) }
        while title.count % 4 != 0 { title.append(0) }
        props.append((2, title))
        section.append32(0); section.append32(props.count)
        var offset = 8 + 8 * props.count
        var values: [UInt8] = []
        for (id, raw) in props {
            section.append32(id); section.append32(offset)
            values += raw; offset += raw.count
        }
        section += values
        section.put32(section.count, at: 0)
        var header: [UInt8] = [0xFE, 0xFF, 0, 0, 6, 0, 2, 0] + [UInt8](repeating: 0, count: 16)
        header.append32(1)
        header += [0xE0, 0x85, 0x9F, 0xF2, 0xF9, 0x4F, 0x68, 0x10, 0xAB, 0x91, 0x08, 0x00, 0x2B, 0x27, 0xB3, 0xD9]
        header.append32(48)
        var set = try PropertySet(bytes: header + section)
        #expect(set.describe(0, set.property(0, 2)!).text == "标题")
        try set.setString(0, 2, "新的标题", label: "Title")
        let reread = try PropertySet(bytes: set.serialized())
        #expect(reread.describe(0, reread.property(0, 2)!).text == "新的标题")
        #expect(reread.property(0, 2)!.type == 0x1E)
    }
}
