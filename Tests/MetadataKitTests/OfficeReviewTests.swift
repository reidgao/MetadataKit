import Foundation
import Testing
@testable import MetadataKit

/// Comments, the people who wrote them, speaker notes, and hidden sheets and slides: everything the finished
/// workbook or presentation doesn't show but anyone with the file can read.
@Suite struct OfficeReviewTests {
    private typealias Sample = OfficeSample

    private static func changes(_ sample: OfficeSample, as name: String) throws -> [Change] {
        try #require(ChangeHistory.read(sample.write(as: name))).changes
    }

    private static func utc(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text) }

    // MARK: Excel

    @Test func excelCommentsShowTheirCellAuthorAndText() throws {
        let sample = Sample.workbook(
            [.init(name: "Quote"), .init(name: "Q1 &amp; Q2", links: [Sample.commentsLink])],
            parts: [Sample.comments(Sample.comment("A1", "We can accept 34000") + Sample.comment("C7", "Check with Olga", author: 1),
                                    authors: ["Marcus Wu", "Priya Nair"])])
        let changes = try Self.changes(sample, as: "budget.xlsx")
        #expect(changes.map(\.kind) == [.comment, .comment])
        #expect(changes.map(\.place) == ["Q1 & Q2!A1", "Q1 & Q2!C7"])
        #expect(changes.map(\.author) == ["Marcus Wu", "Priya Nair"])
        #expect(changes.map(\.after) == ["We can accept 34000", "Check with Olga"])
    }

    /// Office splits text wherever the formatting changes, and often leaves a space alone in its own run.
    @Test func aRunThatIsOnlyASpaceKeepsIt() throws {
        let runs = "<comment ref=\"A1\" authorId=\"0\"><text><r><t>do not</t></r><r><t xml:space=\"preserve\"> </t></r><r><t>accept</t></r></text></comment>"
        let sample = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink])], parts: [Sample.comments(runs)])
        #expect(try Self.changes(sample, as: "budget.xlsx").first?.after == "do not accept")
    }

    @Test func aThreadIsListedOnceWithItsRepliesAndPeople() throws {
        let changes = try Self.changes(.threaded, as: "threaded.xlsx")
        #expect(changes.map(\.kind) == [.comment, .comment, .commentAuthor], "the placeholder for older versions is not a second comment")
        #expect(changes.map(\.after) == ["Keep the floor at 34000", "Agreed", "Olga Brandt"])
        #expect(changes.prefix(2).map(\.author) == ["Priya Nair", "Marcus Wu"])
        #expect(changes.prefix(2).map(\.place) == ["Quote!B1", "Quote!B1"])
        #expect(changes.first?.date == Self.utc("2026-03-03T10:15:30Z"))
    }

    /// The placeholder is all that is left when another program dropped the thread, so it has to be listed.
    @Test func aPlaceholderWithoutItsThreadIsStillAComment() throws {
        let sample = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink])],
                                     parts: [Sample.comments(Sample.comment("B1", "Keep the floor"), authors: ["tc=\(Sample.threadID)"])])
        let changes = try Self.changes(sample, as: "budget.xlsx")
        #expect(changes.map(\.kind) == [.comment] && changes.first?.after == "Keep the floor")
        #expect(changes.first?.author == nil, "an ID is not a name")
    }

    @Test func namesOutliveTheirComments() throws {
        let sample = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink])], parts: [Sample.comments("", authors: ["Marcus Wu", ""])])
        let changes = try Self.changes(sample, as: "budget.xlsx")
        #expect(changes.map(\.kind) == [.commentAuthor] && changes.map(\.after) == ["Marcus Wu"])
    }

    /// Initials or an account name say who it was too.
    @Test func someoneWithoutANameIsStillNamed() throws {
        let deck = Sample.modernDeck().changing("ppt/authors.xml") {
            $0.text = $0.text.replacingOccurrences(of: "name=\"Priya Nair\"", with: "name=\" \"").replacingOccurrences(of: "name=\"Marcus Wu\" initials=\"MW\"", with: "")
        }
        #expect(try Self.changes(deck, as: "pitch.pptx").map(\.author) == ["PN", "marcus"])
        let book = Sample.threaded.changing("xl/persons/person.xml") { $0.text = $0.text.replacingOccurrences(of: "displayName=\"Olga Brandt\" ", with: "") }
        #expect(try Self.changes(book, as: "threaded.xlsx").last?.after == "olga@example.com")
    }

    @Test func hiddenAndVeryHiddenSheetsAreToldApart() throws {
        let sample = Sample.workbook([.init(name: "Quote", state: "visible"), .init(name: "Margins", state: "hidden"), .init(name: "Costs", state: "veryHidden")])
        let hidden = try HiddenItem.read(sample.write(as: "budget.xlsm"))
        #expect(hidden == [HiddenItem(kind: .hiddenSheet, number: 2, name: "Margins"), HiddenItem(kind: .veryHiddenSheet, number: 3, name: "Costs")])
        #expect(try Self.changes(sample, as: "budget.xlsm").isEmpty, "hidden sheets are reported on their own, not as something to remove")
    }

    // MARK: Comment boxes

    /// Excel keeps the box of a comment apart from the comment. Another program may take one away and leave the other.
    @Test func aBoxWithoutItsCommentIsListed() throws {
        let boxes = Sample.box("Priya: keep the floor", row: "11", column: "27") + Sample.box("", row: "1048575", column: "16383")
        let changes = try Self.changes(Sample.drawn(boxes + Sample.button, commented: false), as: "budget.xlsx")
        #expect(changes.map(\.kind) == [.comment, .comment])
        #expect(changes.map(\.place) == ["Quote!AB12", "Quote!XFD1048576"])
        #expect(changes.map(\.after) == ["Priya: keep the floor", nil])
    }

    @Test func aCommentAndItsBoxAreListedOnce() throws {
        let boxes = Sample.box() + Sample.box("Left behind", row: "4", column: "1")
        #expect(try Self.changes(Sample.drawn(boxes), as: "budget.xlsx").map(\.after) == ["We can accept 34000", "Left behind"])
        let thread = Sample.threaded.with(Sample.drawing(Sample.box(column: "1"))).changing(Sample.sheetName(1)) { $0.links.append(Sample.drawingLink) }
        #expect(try Self.changes(thread, as: "threaded.xlsx") == Self.changes(.threaded, as: "threaded.xlsx"))
    }

    /// Without its link to the sheet, a comment or its box tells only the cell.
    @Test func aLostLinkDoesNotMakeTwoOfOneComment() throws {
        let thread = Sample.threaded.changing(Sample.sheetName(1)) { $0.links = [Sample.commentsLink, Sample.drawingLink] }
        let drawn = thread.with(Sample.drawing(Sample.box(column: "1")))
        #expect(try Self.changes(drawn, as: "threaded.xlsx") == Self.changes(thread, as: "threaded.xlsx"))
        for links in [[Sample.commentsLink], [Sample.drawingLink], []] {
            let sample = Sample.drawn(Sample.box()).changing(Sample.sheetName(1)) { $0.links = links }
            #expect(try Self.changes(sample, as: "budget.xlsx").map(\.after) == ["We can accept 34000"])
        }
    }

    @Test func aBoxInTheSameCellOfAnotherSheetIsListed() throws {
        let sample = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink]), .init(name: "Costs", links: [Sample.drawingLink])],
                                     parts: [Sample.comments(Sample.comment("A1", "We can accept 34000")), Sample.drawing(Sample.box("Left behind"))])
        #expect(try Self.changes(sample, as: "budget.xlsx").map(\.place) == ["Quote!A1", "Costs!A1"])
    }

    /// The numbers come from the file, so they can be anything.
    @Test(arguments: [("", "0"), ("-1", "0"), ("0", "-1"), ("0", "16384"), ("9223372036854775807", "0"), ("A", "B")])
    func aBoxWithoutACellIsStillListed(row: String, column: String) throws {
        let changes = try Self.changes(Sample.drawn(Sample.box(row: row, column: column), commented: false), as: "budget.xlsx")
        #expect(changes.map(\.place) == ["Quote"] && changes.map(\.after) == ["Marcus Wu"])
    }

    /// One of the three is enough to know a drawing by.
    @Test(arguments: [("boxes.xml", nil, true), ("boxes.xml", OfficeSample.office + "vmlDrawing", false),
                      ("boxes.vml", "application/octet-stream", false)] as [(String, String?, Bool)])
    func aDrawingIsKnownByItsLinkTypeOrName(name: String, type: String?, isLinked: Bool) throws {
        var drawing = Sample.drawing(Sample.box())
        (drawing.name, drawing.type) = ("xl/drawings/" + name, type)
        let link = Sample.Link(id: "d1", type: "vmlDrawing", target: "../drawings/" + name)
        let sample = Sample.workbook([.init(name: "Quote", links: isLinked ? [link] : [])], parts: [drawing])
        #expect(try Self.changes(sample, as: "budget.xlsx").map(\.after) == ["Marcus Wu"])
    }

    @Test func aBoxInAnotherEncodingIsListed() throws {
        let sample = Sample.drawn(Sample.box(), commented: false).changing("xl/drawings/vmlDrawing1.vml") { $0.bytes = Sample.utf16($0.text) }
        #expect(try Self.changes(sample, as: "budget.xlsx").map(\.after) == ["Marcus Wu"])
    }

    /// Excel doesn't always write valid XML here. The comments are listed all the same, but the check isn't complete.
    @Test func aDrawingThatCannotBeReadHidesNoCommentsAndProvesNothing() throws {
        let twice = "<v:shape o:title=\"1\" o:title=\"2\"/>"
        let sample = Sample.drawn(twice + Sample.box())
        let url = try sample.write(as: "budget.xlsx")
        #expect(ChangeHistory.read(url)?.changes.map(\.after) == ["We can accept 34000"])
        #expect(!HistoryCleaner.canCheck(url))
        #expect(throws: MetadataError.unsupportedStructure(detail: "Office drawing")) { try HistoryCleaner.clean(sample.bytes(), pathExtension: "xlsx") }
        #expect(try HistoryCleaner.canCheck(Sample.drawn(twice + Sample.button).write(as: "budget.xlsx")), "it mentions no comment")
    }

    // MARK: PowerPoint

    @Test func classicSlideComments() throws {
        let changes = try Self.changes(.discussed, as: "pitch.pptx")
        #expect(changes.map(\.kind) == [.slideComment], "the author is named with the comment")
        #expect(changes.first?.place == "1" && changes.first?.author == "Marcus Wu" && changes.first?.after == "Finance accepts 34000")
        // The file says when by the author's own clock, without a time zone.
        #expect(changes.first?.date.map(DateText.display) == "2026-03-03 23:00:00")
    }

    @Test func modernSlideCommentsAndReplies() throws {
        let changes = try Self.changes(Sample.modernDeck(), as: "pitch.pptx")
        #expect(changes.map(\.kind) == [.slideComment, .slideComment])
        #expect(changes.map(\.after) == ["Finance accepts 34000", "Agreed"])
        #expect(changes.map(\.author) == ["Priya Nair", "Marcus Wu"])
        #expect(changes.first?.date == Self.utc("2026-03-03T10:15:30Z"))
    }

    @Test func speakerNotesLeaveOutWhatPowerPointPrintsOnEveryPage() throws {
        let shapes = Sample.shape("", placeholder: "sldImg") + Sample.shape("Do not mention the delay", placeholder: "body")
            + Sample.shape("2", placeholder: "sldNum") + Sample.shape("3/3/2026", placeholder: "dt")
        let sample = Sample.deck([.init(title: "Start"), .init(title: "Plan", links: [Sample.notesLink(2)])], parts: [Sample.notes(shapes, slide: 2)])
        let changes = try Self.changes(sample, as: "pitch.pptx")
        #expect(changes.map(\.kind) == [.speakerNotes])
        #expect(changes.first?.place == "2" && changes.first?.after == "Do not mention the delay")
    }

    /// A shape older versions can't draw is written twice, and Japanese text comes with its reading.
    @Test func textWrittenTwiceIsReadOnce() throws {
        let shape = Sample.shape("Do not mention the delay")
        let twice = "<mc:AlternateContent xmlns:mc=\"http://mc\"><mc:Choice>\(shape)</mc:Choice><mc:Fallback>\(shape)</mc:Fallback></mc:AlternateContent>"
        let deck = Sample.deck([.init(title: "Plan", links: [Sample.notesLink()])], parts: [Sample.notes(twice)])
        #expect(try Self.changes(deck, as: "pitch.pptx").map(\.after) == ["Do not mention the delay"])

        let reading = "<comment ref=\"A1\" authorId=\"0\"><text><r><t>東京</t></r><rPh sb=\"0\" eb=\"2\"><t>トウキョウ</t></rPh></text></comment>"
        let book = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink])], parts: [Sample.comments(reading)])
        #expect(try Self.changes(book, as: "budget.xlsx").map(\.after) == ["東京"])
    }

    /// Google Slides and others write a notes page for every slide, whether or not anyone typed anything.
    @Test func anEmptyNotesPageIsNotSpeakerNotes() throws {
        let page = Sample.notes(Sample.shape("", placeholder: "body") + Sample.shape("1", placeholder: "sldNum"))
        let sample = Sample.deck([.init(title: "Plan", links: [Sample.notesLink()])], parts: [page])
        #expect(try Self.changes(sample, as: "pitch.pptx").isEmpty)
    }

    @Test func aPictureOnTheNotesPageCounts() throws {
        let page = Sample.notes(Sample.shape("", placeholder: "body") + "<p:pic/>")
        let sample = Sample.deck([.init(title: "Plan", links: [Sample.notesLink()])], parts: [page])
        #expect(try Self.changes(sample, as: "pitch.pptx").map(\.kind) == [.speakerNotes])
    }

    @Test(arguments: ["0", "false"])
    func hiddenSlidesHaveTheirNumberAndTitle(value: String) throws {
        let sample = Sample.deck([.init(title: "Museum proposal", attributes: " show=\"1\""), .init(title: "Our margin", attributes: " show=\"\(value)\"")])
        #expect(try HiddenItem.read(sample.write(as: "pitch.pptx")) == [HiddenItem(kind: .hiddenSlide, number: 2, name: "Our margin")])
    }

    // MARK: Files that don't follow the usual pattern

    /// Some programs take away the link and leave the part, so it is still there for anyone who unzips the file.
    @Test(arguments: [true, false])
    func aPartNothingLinksToIsFound(isListed: Bool) throws {
        var part = Sample.comments(Sample.comment("A1", "We can accept 34000"))
        if !isListed { part.type = nil }
        let changes = try Self.changes(Sample.workbook(parts: [part]), as: "budget.xlsx")
        #expect(changes.map(\.after) == ["We can accept 34000"] && changes.first?.place == "A1")
    }

    @Test func aLinkedPartIsFoundWhateverItIsListedAs() throws {
        let sample = Sample.commented.changing("xl/comments1.xml") {
            $0.type = "application/vnd.openxmlformats-officedocument.customXmlProperties+xml"
        }
        #expect(try Self.changes(sample, as: "budget.xlsx").map(\.after) == ["We can accept 34000"])
    }

    /// Without a link, all that is left to go by is what is in the part.
    @Test(arguments: [nil, "application/xml", "application/octet-stream", "text/plain", ""])
    func aPartNothingLeadsToIsFoundUnlessItsTypeSaysWhatItIs(type: String?) throws {
        var part = Sample.comments(Sample.comment("A1", "We can accept 34000"))
        part.type = type
        #expect(try Self.changes(Sample.workbook(parts: [part]), as: "budget.xlsx").map(\.after) == ["We can accept 34000"])
    }

    @Test func otherDataWithAFamiliarNameIsNotAComment() throws {
        let data = Sample.Part(name: "customXml/item1.xml", type: nil, text: "<notes xmlns=\"https://example.com/order\">Fragile</notes>")
        #expect(try Self.changes(Sample.deck(parts: [data]), as: "pitch.pptx").isEmpty)
    }

    /// Part names are compared without case and may be absolute; the Strict form of the format has its own addresses.
    @Test(arguments: [
        ("/xl/comments1.xml", "comments"), ("../Comments1.XML", "comments"), ("../comments%31.xml", "comments"),
        ("../comments1.xml", "http://purl.oclc.org/ooxml/officeDocument/relationships/comments"),
    ])
    func linksAreFollowedHoweverTheyAreWritten(target: String, type: String) throws {
        let sample = Sample.workbook([.init(name: "Quote", links: [.init(id: "c1", type: type, target: target)])],
                                     parts: [Sample.comments(Sample.comment("A1", "We can accept 34000"))])
        #expect(try Self.changes(sample, as: "budget.xlsx").first?.place == "Quote!A1")
    }

    /// A comment part this version doesn't know must not pass for "no comments".
    @Test func anUnknownKindOfCommentPartIsAnError() throws {
        let sample = Sample.commented.changing("xl/comments1.xml") { $0.text = "<discussion xmlns=\"\(Sample.excel)\"/>" }
        #expect(ChangeHistory.read(try sample.write(as: "budget.xlsx")) == nil)
        #expect(throws: (any Error).self) { try HiddenItem.read(sample.write(as: "budget.xlsx")) }
    }

    /// Nobody can say whether a slide that isn't there is hidden.
    @Test func aSlideThatIsMissingIsAnError() throws {
        let sample = Sample.deck([.init(title: "Plan"), .init(title: "Our margin")])
        let damaged = OfficeSample(parts: sample.parts.filter { $0.name != Sample.slideName(2) })
        #expect(throws: MetadataError.self) { try HiddenItem.read(damaged.write(as: "pitch.pptx")) }
    }

    @Test func aFileThatIsNoWorkbookOrPresentationIsAnError() throws {
        let start = Sample.Part(name: Sample.package, type: nil, text: "", links: [.init(id: "main", type: "officeDocument", target: "word/document.xml")])
        let letter = Sample.Part(name: "word/document.xml", type: Sample.office + "wordprocessingml.document.main+xml", text: "<document/>")
        #expect(throws: MetadataError.self) { try HiddenItem.read(OfficeSample(parts: [start, letter]).write(as: "letter.xlsx")) }
        #expect(throws: MetadataError.self) { try HiddenItem.read(OfficeSample(parts: [letter]).write(as: "letter.xlsx")) }
    }

    /// Which of the two a program shows is its own choice, so neither can be ignored.
    @Test func twoPartsWithOneNameAreAnError() throws {
        let twin = Sample.comments(Sample.comment("A1", "Nothing to see"), name: "xl/Comments1.xml")
        #expect(ChangeHistory.read(try Sample.commented.with(twin).write(as: "budget.xlsx")) == nil)
    }

    /// Ten such lines, each repeating the one before ten times, fill all memory.
    @Test func entitiesAreNotExpanded() throws {
        let lines = "<!DOCTYPE comments [<!ENTITY a \"accept\"><!ENTITY b \"&a;&a;\">]>"
        let sample = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink])], parts: [Sample.comments(Sample.comment("A1", "&b;"))])
        #expect(ChangeHistory.read(try sample.changing("xl/comments1.xml") { $0.text = lines + $0.text }.write(as: "budget.xlsx")) == nil)
    }

    @Test func endlessNestingIsAnErrorAndNotACrash() throws {
        let deep = String(repeating: "<r>", count: 100_000) + String(repeating: "</r>", count: 100_000)
        let sample = Sample.workbook([.init(name: "Quote", links: [Sample.commentsLink])], parts: [Sample.comments(deep)])
        #expect(ChangeHistory.read(try sample.write(as: "budget.xlsx")) == nil)
    }

    // MARK: What is said about them

    /// A comment in a workbook doesn't show that the workbook was edited. Tracked changes in Word do.
    @Test func notesAreNotTakenForEditHistory() throws {
        func signals(_ url: URL) -> [AuthenticitySignal.Kind] {
            AuthenticityAnalyzer.analyze(url: url, sections: [], history: ChangeHistory.read(url)).signals.map(\.kind)
        }
        for (name, sample) in [("budget.xlsx", Sample.commented), ("pitch.pptx", .noted)] {
            let url = try sample.write(as: name)
            #expect(signals(url).isEmpty && HistoryCleaner.removesOnlyNotes(url))
        }
        let word = try Support.copy("Tracked.docx")
        #expect(signals(word) == [.hiddenRevisions] && !HistoryCleaner.removesOnlyNotes(word))
    }

    @Test func assignedTasksNameTheirPeople() throws {
        let tasks = Sample.Part(name: "ppt/tasks/task1.xml", type: "application/vnd.ms-office.documenttasks+xml", text: """
        <t:Tasks xmlns:t="http://schemas.microsoft.com/office/tasks/2019/documenttasks"><t:Task id="{T}"><t:History>\
        <t:Event id="{E}"><t:Attribution userId="priya" userName="Priya Nair" userProvider="AD"/></t:Event></t:History></t:Task></t:Tasks>
        """)
        let changes = try Self.changes(Sample.deck(parts: [tasks]), as: "pitch.pptx")
        #expect(changes.map(\.kind) == [.commentAuthor] && changes.map(\.after) == ["Priya Nair"])
    }
}
