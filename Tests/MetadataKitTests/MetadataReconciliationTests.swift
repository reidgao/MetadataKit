import Foundation
import Testing
@testable import MetadataKit

struct MetadataReconciliationTests {
    private typealias Reconcile = MetadataReconciliation

    private func field(_ group: String, _ name: String, _ value: String, editable: Bool = true, copy: Int = 0) -> Field {
        Field(id: FieldID(group: group, name: name, copy: copy), value: value, isEditable: editable, isDeletable: editable)
    }

    private func sections(_ fields: Field...) -> [FieldSection] {
        Dictionary(grouping: fields, by: \.id.group)
            .map { FieldSection(title: $0.key, fields: $0.value) }
            .sorted { $0.title < $1.title }
    }

    @Test func pdfAndOfficeUseQualifiedNames() {
        let author = field("PDF", "Author", "Mira")
        let app = field("PDF", "Creator", "Acrobat")
        let description = field("PDF", "Subject", "A description")
        let keywords = field("XMP-dc", "Subject", "lake, mountain")
        let pdf = sections(author, app, description, keywords, field("PDF", "Title", "  "), field("IFD0", "Artist", "preview"))
        let groups = Reconcile.groups(in: pdf, pathExtension: "PDF")
        #expect(groups.map(\.id) == [.author, .description, .keywords])
        #expect(groups.flatMap(\.fields) == [author, description, keywords])

        let office = sections(field("Summary", "Author", ""), field("Summary", "Comments", ""),
                              field("Summary", "Subject", "separate"), field("Summary", "Keywords", ""),
                              field("Custom", "Author", "unrelated"), field("Summary", "LastModifiedBy", "editor"))
        let changes = Reconcile.plan(selections: [.author: author.id, .description: description.id, .keywords: keywords.id],
                                     from: pdf, sourceExtension: "pdf", to: office, targetExtension: "docx")
        #expect(changes == Changes(edits: [FieldID(group: "Summary", name: "Author"): "Mira",
                                           FieldID(group: "Summary", name: "Comments"): description.value,
                                           FieldID(group: "Summary", name: "Keywords"): keywords.value]))
        #expect(Reconcile.plan(selections: [.author: app.id, .keywords: description.id], from: pdf,
                               sourceExtension: "pdf", to: office, targetExtension: "docx").isEmpty)
    }

    @Test func nonemptySourcesIncludeReadOnlyValuesButNeverOverwriteAmbiguousCopiesOrSidecars() throws {
        let xmp = field("XMP-dc", "Creator", "Embedded")
        let sidecar = field(PhotoPeople.sidecarSectionTitle, "Creator", "Preferred", editable: false)
        let fields = sections(xmp, sidecar, field("IFD0", "Artist", "First"), field("IFD0", "Artist", "Second", copy: 1),
                              field("IPTC", "By-line", "Locked", editable: false), field("IPTC", "Keywords", "  "))
        let group = try #require(Reconcile.groups(in: fields, pathExtension: "jpg").first)
        #expect(group.id == .author)
        #expect(group.fields.count == 5)
        #expect(group.hasConflict)
        let changes = Reconcile.plan(selections: [.author: sidecar.id], from: fields,
                                     sourceExtension: "jpg", to: fields, targetExtension: "jpg")
        #expect(changes == Changes(edits: [xmp.id: sidecar.value]))
        let equivalent = sections(xmp, field("IFD0", "Artist", " Embedded  "))
        #expect(Reconcile.groups(in: equivalent, pathExtension: "jpg").first?.hasConflict == false)
        #expect(Reconcile.plan(selections: [.author: xmp.id], from: equivalent, sourceExtension: "jpg",
                               to: equivalent, targetExtension: "jpg").isEmpty)
    }

    @Test func unrelatedOrInvalidFieldsCannotBeCopiedEvenWithAnExplicitSelection() {
        let gps = field("GPS", "GPSLatitude", "42")
        let serial = field("ExifIFD", "SerialNumber", "123")
        let binary = field("XMP-dc", "Title", "(Binary data 500 bytes)")
        let date = field("ExifIFD", "DateTimeOriginal", "2025-02-29 12:00:00")
        let source = sections(gps, serial, binary, date, field("Custom", "Author", "A"),
                              field("QuickTime", "CreateDate", "2025-03-04 12:00:00"))
        let target = sections(field("XMP-dc", "Title", ""), field("XMP-dc", "Creator", ""),
                              field("XMP-dc", "Subject", ""), field("ExifIFD", "DateTimeOriginal", ""))
        let changes = Reconcile.plan(selections: [.keywords: gps.id, .author: serial.id, .title: binary.id,
                                                  .captureDate: date.id], from: source,
                                     sourceExtension: "jpg", to: target, targetExtension: "jpg")
        #expect(changes.isEmpty)
    }

    @Test func readOnlyPDFAndUnrelatedFormatsGetNoNewFields() {
        let rights = field("XMP-dc", "Rights", "Studio")
        let date = field("ExifIFD", "DateTimeOriginal", "2025-04-13 12:00:00")
        let pdf = sections(field("PDF", "Title", "Signed", editable: false))
        let selections: [Reconcile.Key: FieldID] = [.copyright: rights.id, .captureDate: date.id]
        for ext in ["pdf", "xlsx", "txt", "mp3"] {
            #expect(Reconcile.plan(selections: selections, from: sections(rights, date), sourceExtension: "jpg",
                                   to: pdf, targetExtension: ext).isEmpty)
        }
    }

    @Test func anUnqualifiedEditCannotEraseAlternateLanguages() {
        let title = field("XMP-dc", "Title", "New title")
        let rights = field("XMP-dc", "Rights", "New rights")
        let pdf = sections(field("PDF", "Title", "Old title"), field("XMP-dc", "Title", "Old"),
                           field("XMP-dc", "Title-fr", "Ancien"), field("XMP-dc", "Rights-fr", "Auteur"))
        let changes = Reconcile.plan(selections: [.title: title.id, .copyright: rights.id],
                                     from: sections(title, rights), sourceExtension: "jpg", to: pdf, targetExtension: "pdf")
        #expect(changes == Changes(edits: [FieldID(group: "PDF", name: "Title"): title.value]))
    }

    @Test func captureComponentsCompareTogetherAndCannotBePartiallyOverwritten() throws {
        let date = field("ExifIFD", "DateTimeOriginal", "2025-01-02 12:34:56")
        let offset = field("ExifIFD", "OffsetTimeOriginal", "+05:30")
        let fraction = field("ExifIFD", "SubSecTimeOriginal", "001")
        let same = field("XMP-exif", "DateTimeOriginal", "2025-01-02T12:34:56.001+05:30")
        let target = sections(date, offset, fraction, same)
        let group = try #require(Reconcile.groups(in: target, pathExtension: "jpg").first)
        #expect(group.id == .captureDate)
        #expect(group.fields.count == 2)
        #expect(!group.hasConflict)
        let lessPrecise = field("XMP-exif", "DateTimeOriginal", "2026-01-02 12:34:56")
        #expect(Reconcile.plan(selections: [.captureDate: lessPrecise.id], from: sections(lessPrecise),
                               sourceExtension: "jpg", to: target, targetExtension: "jpg").isEmpty)
        let new = field("XMP-exif", "DateTimeOriginal", "2026-01-02 12:34:56.120Z")
        let changes = Reconcile.plan(selections: [.captureDate: new.id], from: sections(new), sourceExtension: "jpg",
                                     to: sections(date, offset, fraction), targetExtension: "jpg")
        #expect(changes == Changes(edits: [date.id: "2026-01-02 12:34:56", offset.id: "+00:00", fraction.id: "120"]))
        let locked = field("ExifIFD", "OffsetTimeOriginal", "+05:30", editable: false)
        #expect(Reconcile.plan(selections: [.captureDate: new.id], from: sections(new), sourceExtension: "jpg",
                               to: sections(date, locked, fraction), targetExtension: "jpg").isEmpty)
    }

    @Test func onlyExplicitlySelectedMetadataIsRestoredOnAnActualStrippedJPEG() async throws {
        let original = try Support.copy("ExifTool.jpg")
        let output = original.deletingLastPathComponent().appendingPathComponent("export.jpg")
        defer { try? FileManager.default.removeItem(at: original.deletingLastPathComponent()) }
        let tool = Support.exiftool
        try FileManager.default.copyItem(at: original, to: output)
        try await tool.write(output, arguments: ["-all=", "--ICC_Profile:all"])
        try await tool.write(original, arguments: ["-ExifIFD:OffsetTimeOriginal=+08:00", "-ExifIFD:SubSecTimeOriginal=032",
                                                   "-XMP-dc:Subject=sky, mountain, lake"])
        let before = try Data(contentsOf: original)
        let source = try await MetadataFile.load(original, exiftool: tool)
        let target = try await MetadataFile.load(output, exiftool: tool)
        let selections: [Reconcile.Key: FieldID] = [
            .author: FieldID(group: "IFD0", name: "Artist"), .copyright: FieldID(group: "IFD0", name: "Copyright"),
            .keywords: FieldID(group: "XMP-dc", name: "Subject"),
            .captureDate: FieldID(group: "ExifIFD", name: "DateTimeOriginal")
        ]
        let changes = Reconcile.plan(selections: selections, from: source, sourceExtension: "jpg",
                                     to: target, targetExtension: "JPG")
        #expect(!changes.isEmpty)
        try await MetadataFile.save(output, changes, exiftool: tool)
        let saved = try await MetadataFile.load(output, exiftool: tool, strict: true)
        #expect(Support.value(saved, "Creator", group: "XMP-dc") == "Phil Harvey")
        #expect(Support.value(saved, "Rights", group: "XMP-dc") == "Copyright 2004 Phil Harvey")
        #expect(Support.value(saved, "Subject", group: "XMP-dc") == "sky, mountain, lake")
        let packet = try await tool.xmp(output)
        let xml = try XMLDocument(data: Data(packet))
        let entries = try xml.nodes(forXPath: "//*[local-name()='subject']/*[local-name()='Bag']/*[local-name()='li']")
        #expect(entries.compactMap(\.stringValue) == ["sky", "mountain", "lake"])
        #expect(Support.value(saved, "DateTimeOriginal", group: "ExifIFD") == "2001-05-19 18:36:41")
        #expect(Support.value(saved, "OffsetTimeOriginal", group: "ExifIFD") == "+08:00")
        #expect(Support.value(saved, "SubSecTimeOriginal", group: "ExifIFD") == "032")
        #expect(Support.value(saved, "Model", group: "IFD0") == nil)
        #expect(Support.value(saved, "CreateDate", group: "ExifIFD") == nil)
        #expect(try Data(contentsOf: original) == before)
        #expect(Reconcile.plan(selections: selections, from: source, sourceExtension: "jpg",
                               to: saved, targetExtension: "jpg").isEmpty)
    }
}
