import Foundation
import Testing
@testable import MetadataKit

/// What exactly changed, and what exactly a file gives away: found by code, so it can be shown as is.
@Suite struct ChangeHistoryTests {
    private static func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    // MARK: PDF revisions

    @Test func pdfUpdateShowsEachChangeExactly() throws {
        let history = try #require(ChangeHistory.read(Support.fixture("Edited.pdf")))
        #expect(history.revisions == 2)
        let changes = history.changes
        func change(_ kind: Change.Kind, _ place: String) -> Change? { changes.first { $0.kind == kind && $0.place == place } }

        let text = try #require(change(.text, "1"))
        #expect(text.before == "Total: 1,000 USD" && text.after == "Total: 10,000 USD")
        #expect(text.revision == 2)

        let amount = try #require(change(.formField, "Amount"))
        #expect(amount.before == "1000" && amount.after == "10000")

        let title = try #require(change(.property, "Title"))
        #expect(title.before == "Draft invoice" && title.after == "Final invoice")
        #expect(change(.property, "Producer")?.after == "Acrobat 24.1")
        #expect(change(.property, "Author") == nil, "unchanged values are not changes")

        let note = try #require(changes.first { $0.kind == .annotation })
        #expect(note.before == nil && note.after == "Changed per phone call")
        #expect(note.author == "Alice Wong")
        #expect(note.date == Self.utc("2024-03-05T14:29:00Z"))

        #expect(history.earlierVersionsRecoverable)
    }

    @Test func metadataOnlyUpdatesAreFollowedRevisionByRevision() throws {
        let history = try #require(ChangeHistory.read(Support.fixture("Revisions.pdf")))
        #expect(history.revisions == 3)
        let authors = history.changes.filter { $0.place == "Author" }
        #expect(authors.map(\.before) == ["Orphan Author", "Middle Author"])
        #expect(authors.map(\.after) == ["Middle Author", "Latest Author"])
        #expect(authors.map(\.revision) == [2, 3])
    }

    @Test func aPDFSavedOnceHasNoHistory() throws {
        let history = ChangeHistory.read(Support.fixture("PDF.pdf"))
        #expect(history == nil || history?.changes.isEmpty == true)
    }

    // MARK: Word tracked changes and comments

    @Test func wordTrackedChangesAndComments() throws {
        let history = try #require(ChangeHistory.read(Support.fixture("Tracked.docx")))
        let replaced = try #require(history.changes.first { $0.kind == .replacement })
        #expect(replaced.before == "1,000" && replaced.after == "10,000")
        #expect(replaced.author == "Alice Wong")
        #expect(replaced.date == Self.utc("2024-03-05T14:30:00Z"))
        #expect(replaced.place == "Payment total: 1,000 USD")

        let inserted = try #require(history.changes.first { $0.kind == .insertion })
        #expect(inserted.after == "Late fees apply." && inserted.author == "Bob Li")

        let comment = try #require(history.changes.first { $0.kind == .comment })
        #expect(comment.after == "Legal wants 15 days, not 30.")
        #expect(comment.place == "Due within 30 days.")
        #expect(comment.author == "Bob Li")
        #expect(!history.earlierVersionsRecoverable)
    }

    @Test func aWordFileWithoutTrackingHasNoHistory() throws {
        let history = ChangeHistory.read(Support.fixture("OOXML.docx"))
        #expect(history == nil || history?.changes.isEmpty == true)
    }

    // MARK: Exact sensitive details

    @Test func wordPropertiesGiveAwayExactDetails() async throws {
        let s = try await MetadataFile.load(Support.fixture("Tracked.docx"), exiftool: Support.exiftool)
        let details = Details.find(in: s)
        func reveals(_ kind: Detail.Kind) -> [String] { details.filter { $0.kind == kind }.map(\.reveals) }
        #expect(reveals(.email) == ["jane.roe@example.com"])
        #expect(reveals(.phone) == ["+1 415 555 0172"])
        #expect(reveals(.account) == ["jroe"])
        #expect(reveals(.server) == ["finance-srv"])
        #expect(reveals(.editor) == ["Jane Roe"], "written by Jane Roe, last saved by Bob Li")
    }

    private static func field(_ group: String, _ name: String, _ value: String) -> Field {
        Field(id: FieldID(group: group, name: name), value: value, isEditable: true, isDeletable: true)
    }

    @Test(arguments: [
        (#"31 deg 13' 49.44" N, 121 deg 28' 25.32" E"#, 0.31),
        (#"31 deg 13' 49" N, 121 deg 28' 25" E"#, 30.9),
        ("31.2304, 121.4737", 11.1),
    ])
    func locationPrecisionIsMeasured(value: String, metres: Double) {
        let details = Details.find(in: [FieldSection(title: "Composite", fields: [Self.field("Composite", "GPSPosition", value)])])
        let location = details.first { $0.kind == .location }
        #expect(location.flatMap { Double($0.reveals) }.map { abs($0 - metres) < 0.05 * metres } == true, "\(value)")
    }

    /// Lists of numbers in technical fields look like phone numbers to a loose pattern; none of these is one.
    @Test(arguments: [
        ("ICC-header", "ConnectionSpaceIlluminant", "0.9642 1 0.82491"),
        ("ICC_Profile", "MediaWhitePoint", "0.95045 1 1.08905"),
        ("JUMBF", "JUMDType", "(cacb)-0011-0010-800000aa00389b71"),
        ("CanonVRD", "LuminanceCurveLimits", "255 0 255 0"),
        ("ExifIFD", "CompressedBitsPerPixel", "1.230769231"),
        ("XMP-dc", "Description", "255 0 255 0 128 64"),
        ("XMP-dc", "Identifier", "ISBN 978-3-16-148410-0"),
        ("PDF", "Subject", "Invoice 2024-03-05 batch"),
        ("Nikon", "ColorBalance", "1 2 3 4 5 6 7 8"),
    ])
    func numberListsAreNotPhoneNumbers(group: String, name: String, value: String) {
        let details = Details.find(in: [FieldSection(title: group, fields: [Self.field(group, name, value)])])
        #expect(!details.contains { $0.kind == .phone }, "\(group):\(name) = \(value)")
    }

    @Test(arguments: [
        ("Custom", "Telephone number", "415-399-9921", "415-399-9921"),
        ("Custom", "Contact", "jane.roe@example.com, +1 415 555 0172", "+1 415 555 0172"),
        ("XMP-dc", "Description", "Call (020) 7946 0958 before noon", "(020) 7946 0958"),
        ("XMP-dc", "Rights", "Licensing: +86 138 0013 8000", "+86 138 0013 8000"),
    ])
    func realPhoneNumbersAreFound(group: String, name: String, value: String, phone: String) {
        let details = Details.find(in: [FieldSection(title: group, fields: [Self.field(group, name, value)])])
        #expect(details.contains { $0.kind == .phone && $0.reveals == phone }, "\(value)")
    }

    @Test func systemsWebAddressesAndPathsAreRead() {
        let details = Details.find(in: [FieldSection(title: "PDF", fields: [
            Self.field("PDF", "Producer", "Mac OS X 10.15.7 Quartz PDFContext"),
            Self.field("XMP-xmpRights", "WebStatement", "https://intranet.example.com/legal/terms"),
            Self.field("XMP-xmpMM", "DerivedFrom", "/Users/alice/Desktop/contract-final-v3.indd"),
            Self.field("PDF", "CreateDate", "2024:03:05 14:30:00"),
            Self.field("PDF", "PageCount", "12345678901"),
        ])])
        #expect(details.contains { $0.kind == .system && $0.reveals == "Mac OS X 10.15.7" })
        #expect(details.contains { $0.kind == .web && $0.reveals == "intranet.example.com" })
        #expect(details.contains { $0.kind == .account && $0.reveals == "alice" })
        #expect(!details.contains { $0.kind == .phone }, "dates and counts are not phone numbers")
    }
}
