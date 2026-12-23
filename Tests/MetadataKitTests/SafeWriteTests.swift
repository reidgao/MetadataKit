import Darwin
import Foundation
import PDFKit
import Testing
@testable import MetadataKit

@Suite struct SafeWriteTests {
    @Test func stopAtCommitLeavesTheOriginalAndOutputUntouched() async throws {
        let source = try Support.copy("Tracked.docx")
        let parent = source.deletingLastPathComponent()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: parent) }
        let bytes = try Data(contentsOf: source)
        let stamp = try #require(FileFingerprint(source))
        let output = parent.appendingPathComponent("copy.docx")
        let changes = Changes(removeHistory: true)
        await #expect(throws: CancellationError.self) {
            try await MetadataFile.save(source, changes, exiftool: Support.exiftool, beforeCommit: {
                throw CancellationError()
            })
        }
        await #expect(throws: CancellationError.self) {
            try await MetadataFile.exportCleanCopy(from: source, to: output, changes: changes,
                exiftool: Support.exiftool, verify: { staged, _ in
                    #expect(ChangeHistory.read(staged)?.hasRecordedChanges == false)
                }, beforePublish: { throw CancellationError() })
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(FileFingerprint(source) == stamp)
        #expect(try fm.contentsOfDirectory(atPath: parent.path) == [source.lastPathComponent])
    }

    @Test func exclusiveCopiesRejectAliasesAndKeepExistingTargets() async throws {
        let source = try Support.copy("Tracked.docx")
        let parent = source.deletingLastPathComponent()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: parent) }
        let data = try Data(contentsOf: source)
        let link = parent.appendingPathComponent("link.docx")
        let hard = parent.appendingPathComponent("hard.docx")
        let directory = parent.appendingPathComponent("folder.docx")
        let marker = directory.appendingPathComponent("marker")
        let output = parent.appendingPathComponent("copy.docx")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        try fm.linkItem(at: source, to: hard)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: marker)
        for (input, target) in [(source, source), (source, hard), (source, directory), (link, output),
                                (source, link), (source, parent.appendingPathComponent("wrong.doc"))] {
            await #expect(throws: (any Error).self) {
                try await MetadataFile.exportCleanCopy(from: input, to: target, changes: Changes(removeHistory: true),
                                                       exiftool: Support.exiftool)
            }
        }
        #expect(try Data(contentsOf: source) == data)
        #expect(try Data(contentsOf: hard) == data)
        #expect(try Data(contentsOf: marker) == Data("keep".utf8))
        #expect(!fm.fileExists(atPath: output.path))
    }

    @Test func verifiesBeforePublishingAndNeverReplacesAConcurrentOutput() async throws {
        let source = try Support.copy("Tracked.docx")
        let parent = source.deletingLastPathComponent()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: parent) }
        let output = parent.appendingPathComponent("copy.docx")
        await #expect(throws: CancellationError.self) {
            try await MetadataFile.exportCleanCopy(from: source, to: output, changes: Changes(removeHistory: true),
                                                   exiftool: Support.exiftool) { staged, leftovers in
                #expect(!FileManager.default.fileExists(atPath: output.path))
                #expect(ChangeHistory.read(staged)?.hasRecordedChanges == false)
                #expect(leftovers.isEmpty)
                throw CancellationError()
            }
        }
        #expect(try fm.contentsOfDirectory(atPath: parent.path) == [source.lastPathComponent])
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.exportCleanCopy(from: source, to: output, changes: Changes(), exiftool: Support.exiftool) { _, _ in
                try Data("created by a different operation".utf8).write(to: output)
            }
        }
        #expect(try String(contentsOf: output, encoding: .utf8) == "created by a different operation")
    }

    @Test func failedMixedSaveChangesNeitherContentNorAttributes() async throws {
        let source = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let data = try Data(contentsOf: source)
        let attribute = "com.apple.metadata:kMDItemWhereFroms"
        #expect(setxattr(source.path, attribute, "url", 3, 0, 0) == 0)
        let changes = Changes(edits: [
            FieldID(group: "Summary", name: "Author"): "New name",
            FieldID(group: "System", name: "FileModifyDate"): "not a date",
        ], deletions: [FieldID(group: "XAttr", name: attribute)])
        await #expect(throws: MetadataError.invalidDate(field: "FileModifyDate")) {
            try await MetadataFile.save(source, changes, exiftool: Support.exiftool)
        }
        #expect(try Data(contentsOf: source) == data)
        #expect(try FileAttributes.xattrNames(source.path).contains(attribute))
        let oldVersion = try FileAttributes.times(source)
        try Data("another change".utf8).write(to: source)
        #expect(throws: MetadataError.self) {
            try FileAttributes.commit(source, with: Support.fixture("Tracked.docx"), original: oldVersion,
                                      edits: FileAttributes.SystemEdits())
        }
        #expect(try String(contentsOf: source, encoding: .utf8) == "another change")
    }

    @Test func privacyWipePreservesTrustAndResourceForks() async throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let protected = ["com.apple.quarantine", "com.apple.ResourceFork", "org.example.opaque"]
        let removable = "com.apple.metadata:kMDItemWhereFroms"
        for name in protected + [removable] { #expect(setxattr(url.path, name, "data", 4, 0, 0) == 0) }
        let sections = try FileAttributes.sections(url)
        let fields = sections.flatMap(\.fields).filter { $0.id.group == "XAttr" && $0.isDeletable }
        #expect(fields.map(\.id.name) == [removable])
        try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "XAttr", name: "all")]), exiftool: Support.exiftool)
        for name in protected { #expect(getxattr(url.path, name, nil, 0, 0, 0) == 4) }
        #expect(!((try FileAttributes.xattrNames(url.path)).contains(removable)))
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.save(url, Changes(deletions: [FieldID(group: "XAttr", name: "com.apple.quarantine")]),
                                        exiftool: Support.exiftool)
        }
    }

    @Test func acceptingRevisionsPreservesTextAndOtherNodesInACommentRun() throws {
        let archive = try ZipArchive(bytes: [UInt8](Data(contentsOf: Support.fixture("Tracked.docx"))))
        let xml = try #require(try archive.read("word/document.xml"))
        let testNodes = "<w:t>Visible</w:t><w:tab/><w:br/><w:drawing/><w:footnoteReference w:id=\"2\"/>"
        let modified = String(decoding: xml, as: UTF8.self)
            .replacingOccurrences(of: "<w:commentReference", with: testNodes + "<w:commentReference")
        let result = try WordCleaner.clean(archive.patched(["word/document.xml": Array(modified.utf8)]))
        let saved = try ZipArchive(bytes: result)
        let document = try #require(try saved.read("word/document.xml"))
        let text = String(decoding: document, as: UTF8.self)
        for token in ["Visible", "w:tab", "w:br", "w:drawing", "w:footnoteReference"] { #expect(text.contains(token)) }
        #expect(!text.contains("commentReference"))
    }

    @Test func alternatePrefixAndUTF16FormatRevisionAreFoundOutsideBody() throws {
        let url = try Support.copy("OOXML.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let archive = try ZipArchive(bytes: [UInt8](Data(contentsOf: url)))
        let xml = """
        <?xml version="1.0" encoding="UTF-16"?>
        <x:hdr xmlns:x="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <x:p><x:r><x:rPr><x:rPrChange x:author="Private"><x:rPr/></x:rPrChange></x:rPr>
        <x:t>Visible</x:t></x:r></x:p></x:hdr>
        """
        let header = try #require(xml.data(using: .utf16))
        try Data(archive.patched(["word/header1.xml": Array(header)])).write(to: url)
        let history = try #require(ChangeHistory.read(url))
        #expect(history.recordedChangeCount == 1)
        #expect(history.hasRecordedChanges)
        #expect(BatchPlanner.planPreset(url: url, sections: [], hasRemovableHistory: HistoryCleaner.hasRemovableHistory(url), preset: .stripAll).removesHistory)
        let cleaned = try WordCleaner.clean([UInt8](Data(contentsOf: url)))
        try Data(cleaned).write(to: url)
        #expect(ChangeHistory.read(url)?.hasRecordedChanges == false)
        let cleanedHeader = try #require(try ZipArchive(bytes: cleaned).read("word/header1.xml"))
        let text = try XMLDocument(data: Data(cleanedHeader)).xmlString
        #expect(!text.contains("Private"))
        #expect(text.contains("Visible"))
    }

    @Test func signedPDFAndMalformedInspectionFailClosed() throws {
        let signed = try Support.copy("Signed.pdf")
        defer { try? FileManager.default.removeItem(at: signed.deletingLastPathComponent()) }
        let original = try Data(contentsOf: signed)
        #expect(throws: MetadataError.signedPDF) { try FakeRedactionDetector.scrubFakeRedactionsInPlace(at: signed) }
        #expect(try Data(contentsOf: signed) == original)
        #expect(throws: MetadataError.self) { try FakeRedactionDetector.inspect(in: Support.fixture("Malformed.pdf")) }
        #expect(throws: MetadataError.self) { try FakeRedactionDetector.scrubFakeRedactions(in: original, dpi: .infinity) }
    }

    @Test func strictExifInspectionRejectsErrorsAndCorruptSidecarsButAcceptsARealJPEG() async throws {
        let photo = try Support.copy("ExifTool.jpg")
        let dir = photo.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        let initial = try await MetadataFile.load(photo, exiftool: Support.exiftool, strict: true)
        #expect(Support.value(initial, "FileType") == "JPEG")
        let unknown = dir.appendingPathComponent("unknown.bin")
        try Data().write(to: unknown)
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.load(unknown, exiftool: Support.exiftool, strict: true)
        }
        let sidecar = photo.deletingPathExtension().appendingPathExtension("xmp")
        try Data("not valid XML".utf8).write(to: sidecar)
        await #expect(throws: MetadataError.self) {
            try await MetadataFile.load(photo, exiftool: Support.exiftool, strict: true)
        }
        let viewer = try await MetadataFile.load(photo, exiftool: Support.exiftool)
        #expect(Support.value(viewer, "FileType") == "JPEG")
        #expect(ExifTool.permitsInspection(warning: "[minor] Fixed incorrect Makernote entry count"))
        #expect(!ExifTool.permitsInspection(warning: "[Minor] Truncated EXIF data"))
        #expect(!ExifTool.permitsInspection(warning: "Unsupported file format"))
    }

    @Test func sensitiveValuesInLaterTagCopiesAreInspected() {
        let copy = Field(id: FieldID(group: "XMP", name: "Contact", copy: 1),
                         value: "private@example.com", isEditable: false, isDeletable: false)
        #expect(Details.find(in: [FieldSection(title: "XMP", fields: [copy])]).contains { $0.kind == .email })
    }

    @Test func unaffectedPDFPageRetainsTextAndLink() throws {
        let source = try #require(PDFDocument(url: Support.fixture("Edited.pdf")))
        let original = try #require(source.page(at: 0))
        let media = original.bounds(for: .mediaBox)
        let marked = try #require(original.copy() as? PDFPage)
        let unaffected = try #require(original.copy() as? PDFPage)
        for page in [marked, unaffected] {
            for annotation in page.annotations { page.removeAnnotation(annotation) }
        }
        let hit = try #require(source.findString("Total", withOptions: []).first)
        let cover = PDFAnnotation(bounds: hit.bounds(for: original).insetBy(dx: -4, dy: -2),
                                  forType: .square, withProperties: nil)
        cover.interiorColor = .black
        cover.color = .black
        marked.addAnnotation(cover)
        let link = PDFAnnotation(bounds: CGRect(x: media.midX, y: media.midY, width: 30, height: 12),
                                 forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.org/")
        unaffected.addAnnotation(link)
        let document = PDFDocument()
        document.insert(marked, at: 0)
        document.insert(unaffected, at: 1)
        let input = try #require(document.dataRepresentation())
        let output = try #require(try FakeRedactionDetector.scrubFakeRedactions(in: input))
        let result = try #require(PDFDocument(data: output))
        #expect(result.pageCount == 2)
        let flattenedText = result.page(at: 0)?.string ?? ""
        #expect(flattenedText.isEmpty)
        #expect(result.page(at: 1)?.string == unaffected.string)
        #expect(result.page(at: 1)?.annotations.first?.url == link.url)
        #expect(result.page(at: 1)?.bounds(for: .mediaBox) == media)
    }

    @Test func invalidOffsetsAndExcessOutputAreRejected() throws {
        for offset in [TimeShiftOffset(days: .max), TimeShiftOffset(seconds: Double.nan), TimeShiftOffset(seconds: Double.infinity)] {
            #expect(!offset.isValid)
            #expect(offset.formatted == "—")
            #expect(MetadataTimeShift.shift("2025-01-01T12:00:00Z", by: offset) == nil)
        }
        #expect(MetadataTimeShift.shift("2025-02-29T12:00:00Z", by: .init(hours: 2)) == nil)
        let compressed = try Deflate.zlib([UInt8](repeating: 65, count: 500))
        #expect(throws: MetadataError.self) { try Inflate.zlib(compressed, limit: 100) }
        #expect(try Inflate.zlib(compressed, limit: 500).count == 500)
    }

    @Test func scopedTemplateAndFinalCountsAreExact() {
        let title = FieldID(group: "XMP-dc", name: "Title")
        let sections = [FieldSection(title: title.group, fields: [
            Field(id: title, value: "Original", isEditable: true, isDeletable: true),
        ], isGroupDeletable: true)]
        let url = URL(fileURLWithPath: "/tmp/photo.jpg")
        let other = TemplateRule(target: .tag(group: "IPTC", name: title.name), action: .remove)
        let remove = TemplateRule(target: .tag(group: title.group, name: title.name), action: .remove)
        let set = TemplateRule(target: remove.target, action: .set("New"))
        func plan(_ rules: [TemplateRule]) -> BatchFilePlan {
            BatchPlanner.planTemplate(url: url, sections: sections, hasRemovableHistory: false, template: .init(name: "Check", rules: rules))
        }
        #expect(plan([other]).isEmpty)
        #expect(plan([remove, set]).removalCount == 0)
        #expect(plan([remove, set]).editCount == 1)
        let same = TemplateRule(target: remove.target, action: .set("Original"))
        let overlay = BatchPlanner.planPreset(url: url, sections: sections, hasRemovableHistory: false, preset: .stripAll,
                                              overlayTemplate: .init(name: "Check", rules: [same]))
        #expect(overlay.isEmpty)
        #expect(overlay.removalCount == 0)
        #expect(plan([set, remove]).editCount == 0)
        #expect(plan([set, remove]).removalCount == 1)
        let locked = FieldSection(title: "System", fields: [
            Field(id: FieldID(group: "System", name: "FileModifyDate"), value: "", isEditable: true, isDeletable: false),
        ])
        let edit = TemplateRule(target: .semantic(.title), action: .set("New"))
        let pdf = BatchPlanner.planTemplate(url: URL(fileURLWithPath: "/tmp/signed.pdf"), sections: [locked], hasRemovableHistory: false,
                                            template: .init(name: "Check", rules: [edit]))
        #expect(pdf.isEmpty)
    }
}
