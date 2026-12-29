import Foundation
import Testing
@testable import MetadataKit

/// Cleaning takes the comments, their authors and the speaker notes out of a workbook or presentation, with every
/// link and listing that mentions them, and leaves the rest of the file as it was, byte for byte. Records of who
/// edited it have tests of their own.
@Suite struct OfficeCleanerTests {
    private typealias Sample = OfficeSample

    private struct Cleaned {
        let before: ZipArchive
        let after: ZipArchive
        var names: [String] { after.entries.map(\.name) }
        var removed: Set<String> { Set(before.entries.map(\.name)).subtracting(names) }
        func text(_ name: String) throws -> String { try String(decoding: #require(try after.read(name)), as: UTF8.self) }
        /// Parts that are still there but no longer the same.
        var changed: Set<String> {
            get throws { Set(try names.filter { try after.read($0) != before.read($0) }) }
        }
    }

    private static func clean(_ sample: OfficeSample, _ ext: String) throws -> Cleaned {
        let bytes = try sample.bytes()
        let result = try #require(try HistoryCleaner.clean(bytes, pathExtension: ext))
        #expect(try HistoryCleaner.clean(result, pathExtension: ext) == nil, "a cleaned file has nothing left to clean")
        return try Cleaned(before: ZipArchive(bytes: bytes), after: ZipArchive(bytes: result))
    }

    // MARK: Excel

    @Test func excelCommentsLeaveWithTheirLinkAndListing() throws {
        let result = try Self.clean(.commented, "xlsx")
        #expect(result.removed == ["xl/comments1.xml"])
        #expect(try result.changed == ["[Content_Types].xml", "xl/worksheets/_rels/sheet1.xml.rels"], "the sheet itself is not touched")
        #expect(try !result.text("[Content_Types].xml").contains("comments"))
        #expect(try !result.text("xl/worksheets/_rels/sheet1.xml.rels").contains("comments"))
    }

    @Test func threadsLeaveWithTheirPeopleAndPlaceholder() throws {
        let result = try Self.clean(.threaded, "xlsx")
        #expect(result.removed == ["xl/comments1.xml", "xl/threadedComments/threadedComment1.xml", "xl/persons/person.xml"])
        #expect(try result.changed == ["[Content_Types].xml", "xl/worksheets/_rels/sheet1.xml.rels", "xl/_rels/workbook.xml.rels"])
        #expect(try result.text("xl/_rels/workbook.xml.rels").contains("worksheets/sheet1.xml"))
    }

    @Test func aCommentsBoxAndPictureLeaveAndTheButtonStays() throws {
        let result = try Self.clean(Sample.drawn(Sample.box() + Sample.button), "xlsx")
        #expect(result.removed == ["xl/comments1.xml", "xl/media/image1.png"])
        #expect(try result.text("xl/drawings/vmlDrawing1.vml") == Sample.drawing(Sample.button).text)
        let links = try result.text("xl/drawings/_rels/vmlDrawing1.vml.rels")
        #expect(!links.contains("image1.png") && links.contains("image2.png"))
    }

    @Test func aCommentsPictureLeavesASheetOutOfUseToo() throws {
        let sample = Sample.drawn(Sample.box() + Sample.button).changing("xl/workbook.xml") {
            $0.text = $0.text.replacingOccurrences(of: "<sheet name=\"Quote\" sheetId=\"1\" r:id=\"s1\"/>", with: "")
            $0.links = []
        }
        #expect(try Self.clean(sample, "xlsx").removed == ["xl/comments1.xml", "xl/media/image1.png"])
    }

    /// Excel itself writes `<br>` without closing it in these drawings, which no XML reader accepts.
    @Test func aDrawingWithAnUnclosedLineBreakIsCleanedToo() throws {
        let broken = Sample.button.replacingOccurrences(of: "Recalculate", with: "Recalculate<br>now")
        let drawing = try Self.clean(Sample.drawn(Sample.box() + broken), "xlsx").text("xl/drawings/vmlDrawing1.vml")
        #expect(!drawing.contains("Marcus Wu") && drawing.contains("Recalculate<br/>now"))
    }

    /// Closing the line break means rewriting the text, and that takes knowing how it is written.
    @Test func aBrokenDrawingInAnotherEncodingIsNotGuessedAt() throws {
        let shapes = Sample.box() + Sample.button.replacingOccurrences(of: "Recalculate", with: "Réviser<br>")
        let sample = Sample.drawn(shapes).changing("xl/drawings/vmlDrawing1.vml") {
            $0.bytes = Array(("<?xml version=\"1.0\" encoding=\"windows-1252\"?>" + $0.text).data(using: .windowsCP1252) ?? Data())
        }
        #expect(throws: (any Error).self) { try Self.clean(sample, "xlsx") }
    }

    /// The boxes can't be cut out of UTF-16, and the file must not be called damaged for it. Without any, the drawing
    /// is none of the cleaning's business.
    @Test func commentBoxesInAnotherEncodingAreNotPassedOver() throws {
        func sample(_ shapes: String) -> OfficeSample {
            Sample.drawn(shapes).changing("xl/drawings/vmlDrawing1.vml") { $0.bytes = Sample.utf16($0.text) }
        }
        #expect(throws: MetadataError.unsupportedStructure(detail: "Office XML")) { try Self.clean(sample(Sample.box() + Sample.button), "xlsx") }
        #expect(try Self.clean(sample(Sample.button), "xlsx").removed == ["xl/comments1.xml"])
    }

    @Test func aDrawingNothingLeadsToLosesItsCommentBoxesToo() throws {
        let result = try Self.clean(Sample.drawn(Sample.box() + Sample.button).changing(Sample.sheetName(1)) { $0.links = [Sample.commentsLink] }, "xlsx")
        #expect(result.removed == ["xl/comments1.xml", "xl/media/image1.png"])
        #expect(try result.text("xl/drawings/vmlDrawing1.vml") == Sample.drawing(Sample.button).text)
    }

    @Test func aBoxWithoutItsCommentLeavesToo() throws {
        let sample = Sample.drawn(Sample.box() + Sample.button, commented: false)
        let result = try Self.clean(sample, "xlsx")
        #expect(result.removed == ["xl/media/image1.png"])
        #expect(try result.text("xl/drawings/vmlDrawing1.vml") == Sample.drawing(Sample.button).text)
        #expect(try HistoryCleaner.hasRemovableHistory(sample.write(as: "budget.xlsx")))
    }

    // MARK: PowerPoint

    @Test func notesAndCommentsLeaveTheSlideAsItWas() throws {
        let sample = Sample.deck([.init(title: "Museum proposal", links: [Sample.notesLink(), Sample.slideCommentsLink])], links: [Sample.authorsLink],
                                 parts: [Sample.authors, Sample.slideComments, Sample.notes(Sample.shape("Do not mention the delay"))])
        let result = try Self.clean(sample, "pptx")
        #expect(result.removed == ["ppt/commentAuthors.xml", "ppt/comments/comment1.xml", "ppt/notesSlides/notesSlide1.xml",
                                   "ppt/notesSlides/_rels/notesSlide1.xml.rels"])
        #expect(try result.changed == ["[Content_Types].xml", "ppt/_rels/presentation.xml.rels", "ppt/slides/_rels/slide1.xml.rels"])
    }

    /// A slide points to its modern comments from within, so that mark has to go or PowerPoint calls the file damaged.
    @Test func aSlidesOwnMentionOfItsCommentsGoesWithThem() throws {
        // Line breaks in a description and a space alone in its run are what rewriting the slide would lose.
        let picture = "<p:pic><p:cNvPr id=\"9\" name=\"P\" descr=\"A cat&#10;&#10;by the window\"/></p:pic><a:t> </a:t><a:t>Q&amp;A</a:t>"
        func deck(_ ending: String) -> OfficeSample { Sample.modernDeck(ending: picture + ending) }

        let both = try Self.clean(deck("<p:extLst>\(Sample.commentMark)\(Sample.otherMark)</p:extLst>"), "pptx")
        #expect(both.removed == ["ppt/comments/modernComment_100_0.xml", "ppt/authors.xml"])
        func slide(_ ending: String) throws -> String {
            Sample.declaration + (try #require(deck(ending).parts.first { $0.name == Sample.slideName(1) })).text
        }
        #expect(try both.text(Sample.slideName(1)) == slide("<p:extLst>\(Sample.otherMark)</p:extLst>"))

        let alone = try Self.clean(deck("<p:extLst>\(Sample.commentMark)</p:extLst>"), "pptx")
        #expect(try alone.text(Sample.slideName(1)) == slide(""), "a list that held nothing else goes too")
    }

    @Test func whatOnlyLooksLikeMarkupIsNotCut() throws {
        let decoy = "<!-- <p:extLst> --><a:t><![CDATA[</a:t> <p:extLst> a > b]]></a:t><?note <p:extLst> ?><p:cNvPr id=\"9\" name='a \"> b'/>"
        let result = try Self.clean(Sample.modernDeck(ending: decoy + "<p:extLst>\(Sample.commentMark)</p:extLst>"), "pptx")
        let slide = try result.text(Sample.slideName(1))
        #expect(slide.hasSuffix("</p:cSld>" + decoy + "</p:sld>"), "\(slide)")
    }

    private static func image(_ number: Int) -> Sample.Link {
        Sample.Link(id: "p\(number)", type: "image", target: "../media/image\(number).png")
    }

    @Test func onlyWhatTheNotesAloneUsedLeavesWithThem() throws {
        let master = Sample.Link(id: "nm", type: "notesMaster", target: "../notesMasters/notesMaster1.xml")
        let sample = Sample.deck(
            [.init(title: "Plan", links: [Sample.notesLink(), Self.image(1)])],
            links: [.init(id: "nm", type: "notesMaster", target: "notesMasters/notesMaster1.xml")],
            parts: [Sample.notes(Sample.shape("Do not mention the delay"), links: [Self.image(1), Self.image(2), master]),
                    .init(name: "ppt/media/image1.png", type: nil, text: "also on the slide"),
                    .init(name: "ppt/media/image2.png", type: nil, text: "only in the notes"),
                    .init(name: "ppt/media/image3.png", type: nil, text: "used by nothing before either"),
                    .init(name: "ppt/notesMasters/notesMaster1.xml", type: Sample.office + "presentationml.notesMaster+xml", text: "<p:notesMaster \(Sample.slideSpaces)/>")])
        let result = try Self.clean(sample, "pptx")
        #expect(result.removed == ["ppt/notesSlides/notesSlide1.xml", "ppt/notesSlides/_rels/notesSlide1.xml.rels", "ppt/media/image2.png"])
    }

    /// Some programs drop a slide's link to its notes and leave the page, with all that is on it, in the file.
    @Test func whatLooseNotesAloneUsedLeavesWithThem() throws {
        let result = try Self.clean(Sample.deck([.init(title: "Plan", links: [Self.image(1)])], parts: [
            Sample.notes(Sample.shape("Do not mention the delay"), links: [Self.image(1), Self.image(2)]),
            .init(name: "ppt/media/image1.png", type: nil, text: "also on the slide"),
            .init(name: "ppt/media/image2.png", type: nil, text: "only in the notes"),
        ]), "pptx")
        #expect(result.removed == ["ppt/notesSlides/notesSlide1.xml", "ppt/notesSlides/_rels/notesSlide1.xml.rels", "ppt/media/image2.png"])
    }

    /// Notes point back to their slide, but they don't take it along, whether or not it still points to them.
    @Test(arguments: [[OfficeSample.notesLink(9)], []])
    func aSlideOutOfUseLosesNothingButItsNotes(link: [OfficeSample.Link]) throws {
        let result = try Self.clean(Sample.deck(parts: [
            .init(name: Sample.slideName(9), type: Sample.office + "presentationml.slide+xml", text: "<p:sld \(Sample.slideSpaces)/>",
                  links: link + [Self.image(1)]),
            Sample.notes(Sample.shape("Do not mention the delay"), slide: 9, links: [Self.image(1), Self.image(2)]),
            .init(name: "ppt/media/image1.png", type: nil, text: "on the slide out of use as well"),
            .init(name: "ppt/media/image2.png", type: nil, text: "only in the notes"),
        ]), "pptx")
        #expect(result.removed == ["ppt/notesSlides/notesSlide9.xml", "ppt/notesSlides/_rels/notesSlide9.xml.rels", "ppt/media/image2.png"])
    }

    // MARK: What stays

    /// A slide nothing leads to is still in the file. Its picture stays with it, though the notes used that too.
    @Test func whatAPartOutOfUseNeedsStays() throws {
        let result = try Self.clean(Sample.deck([.init(title: "Plan", links: [Sample.notesLink()])], parts: [
            Sample.notes(Sample.shape("Do not mention the delay"), links: [Self.image(1)]),
            .init(name: Sample.slideName(9), type: Sample.office + "presentationml.slide+xml", text: "<p:sld \(Sample.slideSpaces)/>", links: [Self.image(1)]),
            .init(name: "ppt/media/image1.png", type: nil, text: "on the notes page and on the slide out of use"),
        ]), "pptx")
        #expect(result.removed == ["ppt/notesSlides/notesSlide1.xml", "ppt/notesSlides/_rels/notesSlide1.xml.rels"])
    }

    @Test func whatIsHiddenIsNeverRemoved() throws {
        let cells = "<row r=\"1\" hidden=\"1\"><c r=\"A1\"><v>1</v></c><c r=\"B1\"><v>2</v></c></row>"
        let book = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink], opening: "<cols><col min=\"2\" max=\"2\" hidden=\"1\"/></cols>", rows: cells),
                                    .init(name: "Margins", state: "hidden")],
                                   ending: "<definedNames>\(Sample.definedName("Floor"))</definedNames>",
                                   parts: [Sample.comments(Sample.comment("A1", "We can accept 34000"))])
        #expect(try Self.clean(book, "xlsx").changed.isDisjoint(with: ["xl/workbook.xml", Sample.sheetName(1), Sample.sheetName(2)]))
        let deck = Sample.deck([.init(title: "Plan", links: [Sample.notesLink()]), .init(title: "Our margin", attributes: " show=\"0\"")],
                               parts: [Sample.notes(Sample.shape("Do not mention the delay"))])
        #expect(try Self.clean(deck, "pptx").changed.isDisjoint(with: ["ppt/presentation.xml", "ppt/slides/slide2.xml"]))
    }

    @Test(arguments: [("xlsx", OfficeSample.workbook([.init(name: "Quote"), .init(name: "Margins", state: "hidden")])), ("pptx", OfficeSample.deck())])
    func aFileWithNothingToRemoveIsLeftAlone(ext: String, sample: OfficeSample) throws {
        #expect(try HistoryCleaner.clean(sample.bytes(), pathExtension: ext) == nil)
    }

    // MARK: When it can't be done safely

    /// Something unknown in the slide still points to the comments: better no copy than one PowerPoint calls damaged.
    @Test func aMentionNobodyKnowsStopsTheCleaning() throws {
        let sample = Sample.modernDeck(ending: "<p:future r:id=\"m1\"/>")
        #expect(throws: MetadataError.self) { try HistoryCleaner.clean(sample.bytes(), pathExtension: "pptx") }
    }

    /// Nobody has seen one, but the format allows it. The mention inside the slide must not be missed.
    @Test func aSlideInAnotherEncodingIsNotLeftPointingNowhere() throws {
        let bytes = try Sample.modernDeck().changing(Sample.slideName(1)) { $0.bytes = Sample.utf16($0.text) }.bytes()
        #expect(try OfficeReview(bytes: bytes).changes.count == 2)
        #expect(throws: MetadataError.unsupportedStructure(detail: "Office XML")) { try HistoryCleaner.clean(bytes, pathExtension: "pptx") }
    }

    /// As with a signed PDF: the signature is worth more than the cleaning, and what stays is reported.
    @Test(arguments: [("budget.xlsx", OfficeSample.commented, "comment"), ("pitch.pptx", .noted, "speakerNotes")])
    func aSignedFileKeepsItsSignature(name: String, sample: OfficeSample, category: String) async throws {
        let url = try sample.signed.write(as: name)
        #expect(HistoryCleaner.obstacle(url) == .signedOffice && !HistoryCleaner.hasRemovableHistory(url))
        #expect(throws: MetadataError.signedOffice) { try HistoryCleaner.clean(sample.signed.bytes(), pathExtension: url.pathExtension) }
        let inspection = try await SanitizationCertificate.Inspection.read(url, exiftool: Support.exiftool)
        #expect(!inspection.hasRemovableHistory && inspection.remaining == [.init(category: category, count: 1)])
        #expect(try HistoryCleaner.obstacle(sample.write(as: name)) == nil)
    }

    @Test func savingLeavesTheOriginalWhenCleaningFails() async throws {
        let url = try Sample.modernDeck(ending: "<p:future r:id=\"m1\"/>").write(as: "pitch.pptx")
        let original = try Data(contentsOf: url)
        await #expect(throws: MetadataError.self) { try await MetadataFile.save(url, Changes(removeHistory: true), exiftool: Support.exiftool) }
        #expect(try Data(contentsOf: url) == original)
    }

    // MARK: Whole flow

    @Test(arguments: [("budget.xlsx", OfficeSample.threaded), ("budget.xlsm", .commented), ("pitch.pptx", .modernDeck()), ("pitch.pptm", .noted), ("show.ppsx", .discussed),
                      ("shared.xlsx", .shared), ("edited.pptx", .edited)])
    func aCleanCopyIsVerified(name: String, sample: OfficeSample) async throws {
        let source = try sample.write(as: name)
        #expect(HistoryCleaner.supports(source) && HistoryCleaner.hasRemovableHistory(source))
        let original = try Data(contentsOf: source)
        let copy = source.deletingLastPathComponent().appendingPathComponent("clean-" + name)
        try await MetadataFile.exportCleanCopy(from: source, to: copy, changes: Changes(removeHistory: true), exiftool: Support.exiftool)
        #expect(try Data(contentsOf: source) == original)
        #expect(!HistoryCleaner.hasRemovableHistory(copy))

        let before = try await SanitizationCertificate.Audit.read(source, exiftool: Support.exiftool)
        let after = try await SanitizationCertificate.Audit.read(copy, exiftool: Support.exiftool)
        let certificate = SanitizationCertificate(fileName: name, before: before, after: after)
        #expect(certificate.historyScrubbed && certificate.verifiedClean && certificate.remaining.isEmpty)
    }

    /// The certificate names what stayed behind and gives none of its contents away.
    @Test func aCopyThatKeepsAHiddenSheetSaysSo() async throws {
        let source = try Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink]), .init(name: "Margins", state: "hidden")],
                                         parts: [Sample.comments(Sample.comment("A1", "We can accept 34000"))]).write(as: "budget.xlsx")
        let before = try await SanitizationCertificate.Audit.read(source, exiftool: Support.exiftool)
        try await MetadataFile.save(source, Changes(removeHistory: true), exiftool: Support.exiftool)
        let after = try await SanitizationCertificate.Audit.read(source, exiftool: Support.exiftool)
        let certificate = SanitizationCertificate(fileName: "budget.xlsx", before: before, after: after)
        #expect(!certificate.verifiedClean && certificate.historyScrubbed)
        #expect(certificate.remaining == [.init(category: "hiddenSheet", count: 1)])
        let json = try String(decoding: certificate.encodeJSON(), as: UTF8.self)
        #expect(json.contains("hiddenSheet") && !json.contains("Margins") && !json.contains("Marcus Wu"))
    }
}
