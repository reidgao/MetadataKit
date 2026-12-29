import Foundation
import PDFKit
import Testing
@testable import MetadataKit

/// "Verified clean" is a promise to someone about to send the file: it may only be made when nothing was found
/// and everything could be checked. Otherwise the report says what is still there.
@Suite struct VerifiedCleanTests {
    private static func certificate(_ url: URL) async throws -> SanitizationCertificate {
        let audit = try await SanitizationCertificate.Audit.read(url, exiftool: Support.exiftool)
        return SanitizationCertificate(fileName: url.lastPathComponent, before: audit, after: audit)
    }

    struct Leftover: Sendable, CustomTestStringConvertible {
        let file: String
        let sample: OfficeSample
        let category: String
        var count = 1
        var testDescription: String { "\(file): \(count) × \(category)" }
    }

    private static let hiddenRows = "<row r=\"1\" hidden=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\" hidden=\"1\"><c r=\"A2\"><v>2</v></c></row>"
    private static let hidingRows = OfficeSample.workbook([.init(name: "Quote", rows: hiddenRows)])

    /// Each file holds one kind of thing its reader was not meant to see, and nothing else.
    static let leftovers: [Leftover] = [
        .init(file: "comment.xlsx", sample: .commented, category: "comment"),
        .init(file: "box.xlsx", sample: .drawn(OfficeSample.box(), commented: false), category: "comment"),
        .init(file: "author.xlsx", sample: .workbook([.init(name: "Quote", links: [OfficeSample.commentsLink])], parts: [OfficeSample.comments("")]),
              category: "commentAuthor"),
        .init(file: "hidden.xlsx", sample: .workbook([.init(name: "Quote"), .init(name: "Margins", state: "hidden")]), category: "hiddenSheet"),
        .init(file: "very-hidden.xlsm", sample: .workbook([.init(name: "Quote"), .init(name: "Margins", state: "veryHidden")]),
              category: "veryHiddenSheet"),
        .init(file: "rows.xlsx", sample: hidingRows, category: "hiddenRow", count: 2),
        .init(file: "columns.xltx", sample: .workbook([.init(name: "Quote", opening: "<cols><col min=\"2\" max=\"3\" hidden=\"1\"/></cols>")]),
              category: "hiddenColumn", count: 2),
        .init(file: "name.xlsx", sample: .names(OfficeSample.definedName("Floor")), category: "hiddenName"),
        .init(file: "shared.xlsx", sample: .shared, category: "editRecord", count: 2),
        .init(file: "edited.pptx", sample: .edited, category: "editRecord"),
        .init(file: "notes.pptx", sample: .noted, category: "speakerNotes"),
        .init(file: "comment.pptm", sample: .discussed, category: "slideComment"),
        .init(file: "thread.pptx", sample: OfficeSample.modernDeck(), category: "slideComment", count: 2),
        .init(file: "author.pptx", sample: .deck(links: [OfficeSample.authorsLink], parts: [OfficeSample.authors]), category: "commentAuthor"),
        .init(file: "hidden.pptx", sample: .deck([.init(title: "Museum proposal"), .init(title: "Our margin", attributes: " show=\"0\"")]),
              category: "hiddenSlide"),
    ]

    @Test(arguments: leftovers)
    func whatIsStillInTheFileIsNamed(_ leftover: Leftover) async throws {
        let url = try leftover.sample.write(as: leftover.file)
        let certificate = try await Self.certificate(url)
        #expect(!certificate.verifiedClean)
        #expect(certificate.remaining == [.init(category: leftover.category, count: leftover.count)])
    }

    @Test(arguments: [("plain.xlsx", OfficeSample.workbook()), ("plain.pptx", OfficeSample.deck())])
    func aFileWithNothingLeftIsVerified(name: String, sample: OfficeSample) async throws {
        let certificate = try await Self.certificate(sample.write(as: name))
        #expect(certificate.verifiedClean && certificate.remaining.isEmpty)
    }

    /// The comments are there but can't be read, so nothing may be said about them.
    @Test func aDamagedPartIsAnErrorAndNotACleanResult() async throws {
        let damaged = OfficeSample.commented.changing("xl/comments1.xml") { $0.text = "<comments><authors>" }
        let url = try damaged.write(as: "damaged.xlsx")
        await #expect(throws: (any Error).self) { try await Self.certificate(url) }
    }

    /// Older and other formats can hold the same things, and nothing here reads them.
    @Test(arguments: ["Plain.doc", "FlashPix.ppt"])
    func aFormatThatCannotBeCheckedIsNeverVerified(fixture: String) async throws {
        let certificate = try await Self.certificate(Support.copy(fixture))
        #expect(!certificate.verifiedClean)
        #expect(certificate.remaining.contains(.init(category: "notChecked", count: 1)))
    }

    /// A workbook that lost its extension still has its comments, and so has one another program gave its own.
    @Test(arguments: ["budget", "budget.zip", "budget.xlsb", "budget.ods", "budget.numbers", "budget.et"])
    func aFileThatCouldHoldThemIsKnownByItsContents(name: String) throws {
        #expect(try !HistoryCleaner.canCheck(OfficeSample.commented.write(as: name)))
        #expect(try !HistoryCleaner.canCheck(Support.copy("Plain.doc", as: name)))
    }

    @Test(arguments: ["letter.rtf", "letter.fodt", "letter.wpd"])
    func formatsThatAreOnlyTextAreKnownByTheirName(name: String) throws {
        #expect(try !HistoryCleaner.canCheck(Support.copy("PDF.pdf", as: name)))
    }

    /// Pages, Numbers and Keynote can save a document as a folder.
    @Test func aFolderIsNotCalledChecked() {
        #expect(!HistoryCleaner.canCheck(FileManager.default.temporaryDirectory))
    }

    @Test(arguments: ["PDF.pdf", "Real.docx", "ExifTool.jpg"])
    func formatsThatAreReadOrHoldNothingOfTheKindCount(fixture: String) {
        #expect(HistoryCleaner.canCheck(Support.fixture(fixture)))
    }

    @Test func anEmptyFileHoldsNothing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(HistoryCleaner.canCheck(url))
    }

    /// A chart brings its whole workbook along, with everything in it.
    @Test(arguments: [
        try OfficeSample.commented.bytes(),
        try OfficeSample.workbook([.init(name: "Quote"), .init(name: "Margins", state: "hidden")]).bytes(),
        try hidingRows.bytes(),
        try OfficeSample.shared.bytes(),
        try OfficeSample.deck(embedding: OfficeSample.commented.bytes()).bytes(),
        [0xD0, 0xCF, 0x11, 0xE0],
    ])
    func anEmbeddedFileThatHoldsThemIsNotPassedOver(file: [UInt8]) async throws {
        let certificate = try await Self.certificate(OfficeSample.deck(embedding: file).write(as: "pitch.pptx"))
        #expect(!certificate.verifiedClean)
        #expect(certificate.remaining == [.init(category: "notChecked", count: 1)])
    }

    /// Most embedded workbooks only feed a chart. They must not make every presentation look doubtful.
    @Test func anEmbeddedWorkbookWithNothingInItIsFine() async throws {
        let certificate = try await Self.certificate(OfficeSample.deck(embedding: OfficeSample.workbook().bytes()).write(as: "pitch.pptx"))
        #expect(certificate.verifiedClean)
    }

    /// Reading them all could take forever, and stopping halfway without a word would be a guess.
    @Test func moreEmbeddedFilesThanAnyoneAddsAreNotPassedOver() async throws {
        let workbook = try OfficeSample.workbook().bytes()
        let files = (1...501).map { OfficeSample.Part(name: "ppt/embeddings/sheet\($0).xlsx", type: nil, text: "", bytes: workbook) }
        let certificate = try await Self.certificate(OfficeSample.deck(parts: files).write(as: "pitch.pptx"))
        #expect(certificate.remaining == [.init(category: "notChecked", count: 1)])
    }

    // MARK: Comments in a PDF

    private static func pdf(_ annotations: [PDFAnnotation]) throws -> URL {
        let page = PDFPage()
        annotations.forEach(page.addAnnotation)
        let document = PDFDocument()
        document.insert(page, at: 0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        try #require(document.write(to: url))
        return url
    }

    private static func annotation(_ type: PDFAnnotationSubtype, _ text: String?) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 40, height: 20), forType: type, withProperties: nil)
        annotation.contents = text
        return annotation
    }

    /// Only comments that came or went between two versions are listed.
    @Test func aPDFWithACommentIsNotVerified() async throws {
        let url = try Self.pdf([Self.annotation(.text, "We can accept 34000")])
        defer { try? FileManager.default.removeItem(at: url) }
        let certificate = try await Self.certificate(url)
        #expect(!certificate.verifiedClean && certificate.remaining.contains(.init(category: "notChecked", count: 1)))
    }

    @Test func linksAndFormFieldsInAPDFAreNoComments() throws {
        let link = Self.annotation(.link, nil)
        link.url = URL(string: "https://example.com")
        let field = Self.annotation(.widget, nil)
        field.widgetFieldType = .text
        field.fieldName = "Name"
        let url = try Self.pdf([link, field])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(HistoryCleaner.canCheck(url))
    }

    // MARK: The printed certificate

    private static func page(_ url: URL) async throws -> String {
        let data = try await certificate(url).renderPDF(language: "en")
        return try #require(PDFDocument(data: data)?.string)
    }

    /// A sheet, and the two rows hidden on another one.
    @Test func thePrintedCertificateCountsWhatIsHidden() async throws {
        let sample = OfficeSample.workbook([.init(name: "Quote", rows: Self.hiddenRows), .init(name: "Margins", state: "hidden")])
        let page = try await Self.page(sample.write(as: "budget.xlsx"))
        #expect(page.contains("Review the remaining findings") && !page.contains("Margins"))
        #expect(page.contains("Hidden content 3 3") && page.contains("Changes, comments and notes 0 0"), "before and after: \(page)")
    }

    /// A zero would say that somebody looked.
    @Test func thePrintedCertificateSaysWhatWasNotChecked() async throws {
        let page = try await Self.page(Support.copy("FlashPix.ppt"))
        #expect(page.contains("Comments, notes and hidden content were not fully checked") && !page.contains("No findings in the checks below"))
        for row in ["Earlier document versions", "Changes, comments and notes", "Hidden content"] {
            // PDFKit puts no space before a dash.
            #expect(page.contains("\(row)— —"), "\(page)")
        }
    }

    // MARK: Word and PDF

    /// Word marks and earlier PDF versions stay named too when a preset keeps them.
    @Test(arguments: [("Tracked.docx", ["comment", "recordedChange"]), ("Edited.pdf", ["earlierVersion"])])
    func keptHistoryIsNamed(fixture: String, categories: [String]) async throws {
        let remaining = try await Self.certificate(Support.copy(fixture)).remaining.map(\.category)
        #expect(Set(categories).isSubset(of: remaining), "\(remaining)")
    }
}
