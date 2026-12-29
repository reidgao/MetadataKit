import Foundation
import Testing
@testable import MetadataKit

/// Who edited a workbook or presentation, and when: Excel keeps a log of it in a shared workbook and a view for each
/// person, PowerPoint a list of everyone's edits. Neither shows it. It is a record and no content, so it can go.
@Suite struct OfficeEditRecordTests {
    private typealias Sample = OfficeSample

    private static func changes(_ sample: OfficeSample, as name: String) throws -> [Change] {
        try #require(ChangeHistory.read(sample.write(as: name))).changes
    }

    /// The entries that are gone, the ones that are still there but changed, and the file afterwards.
    private static func clean(_ sample: OfficeSample, _ ext: String) throws -> (removed: Set<String>, changed: Set<String>, file: ZipArchive) {
        let bytes = try sample.bytes()
        let result = try #require(try HistoryCleaner.clean(bytes, pathExtension: ext))
        #expect(try HistoryCleaner.clean(result, pathExtension: ext) == nil, "a cleaned file has nothing left to clean")
        let (before, after) = try (ZipArchive(bytes: bytes), ZipArchive(bytes: result))
        let names = after.entries.map(\.name)
        return (Set(before.entries.map(\.name)).subtracting(names), Set(try names.filter { try after.read($0) != before.read($0) }), after)
    }

    private static func text(_ name: String, in file: ZipArchive) throws -> String { try String(decoding: #require(try file.read(name)), as: UTF8.self) }

    // MARK: Finding it

    /// A workbook that was shared for months has hundreds of entries for the same few people.
    @Test func theLogOfASharedWorkbookNamesEachPersonOnce() throws {
        let changes = try Self.changes(.shared, as: "budget.xlsx")
        #expect(changes.map(\.kind) == [.editRecord, .editRecord])
        #expect(changes.map(\.author) == ["Priya Nair", "Marcus Wu"], "the view is Priya's too")
        // The log says when by the clock of whoever saved, without a time zone.
        #expect(changes.map { $0.date.map(DateText.display) } == ["2026-03-05 18:30:00", "2026-03-04 09:00:00"])
        #expect(changes.allSatisfy { $0.after == nil && $0.place.isEmpty })
    }

    /// Excel drops the log when sharing ends, and leaves everyone's view behind. It ends the name in its own language.
    @Test func aPersonalViewNamesSomeoneWithoutTheLog() throws {
        let list = Sample.workbookView("Priya Nair - 個人檢視畫面") + Sample.workbookView("For printing", id: "{V2}", isPersonal: false)
        let changes = try Self.changes(Sample.workbook(ending: Sample.workbookViews(list)), as: "budget.xlsx")
        #expect(changes.map(\.kind) == [.editRecord] && changes.map(\.author) == ["Priya Nair - 個人檢視畫面"], "a view the author made is no record")
    }

    @Test func powerPointKeepsWhoEditedThePresentation() throws {
        let changes = try Self.changes(.edited, as: "pitch.pptx")
        #expect(changes.map(\.kind) == [.editRecord] && changes.first?.author == "Priya Nair")
        #expect(changes.first?.date == ISO8601DateFormatter().date(from: "2026-03-03T10:15:30Z"))
    }

    @Test(arguments: [("name=\" \" email=\"priya@example.com\" userId=\"1a2b3c\"", "priya@example.com"), ("userId=\"1a2b3c\"", "1a2b3c")])
    func someoneWithoutANameIsStillNamed(person: String, name: String) throws {
        #expect(try Self.changes(Sample.deck(links: [Sample.changesLink], parts: [Sample.edits(by: person)]), as: "pitch.pptx").map(\.author) == [name])
    }

    /// It still holds what was changed, and old values with it.
    @Test func aRecordThatNamesNobodyCounts() throws {
        let log = Sample.workbook(links: Sample.logLinks, parts: Sample.log(savedBy: [("", "2026-03-03T10:15:30")]))
        #expect(try Self.changes(log, as: "budget.xlsx").map(\.kind) == [.editRecord])
        #expect(try Self.changes(Sample.deck(links: [Sample.changesLink], parts: [Sample.edits(by: "")]), as: "pitch.pptx").map(\.kind) == [.editRecord])
    }

    /// The people who have a shared workbook open. Excel writes the list even when nobody has.
    @Test func whoHasTheWorkbookOpenIsNamed() throws {
        let empty = Sample.workbook(links: Sample.logLinks, parts: Sample.log(savedBy: []).filter { $0.name.hasSuffix("userNames.xml") })
        #expect(try Self.changes(empty, as: "budget.xlsx").isEmpty)
        let open = empty.changing("xl/revisions/userNames.xml") {
            $0.text = "<users xmlns=\"\(Sample.excel)\" count=\"1\"><userInfo guid=\"{V}\" name=\"Olga Brandt\" id=\"-1\" dateTime=\"2026-03-06T08:00:00\"/></users>"
        }
        #expect(try Self.changes(open, as: "budget.xlsx").map(\.author) == ["Olga Brandt"])
    }

    /// Some programs take away the links and leave the parts, so they are still there for anyone who unzips the file.
    @Test(arguments: ["xl/revisions/revisionHeaders.xml", "xl/revisions/revisionLog1.xml"])
    func aPartNothingLinksToIsFound(name: String) throws {
        let part = try #require(Sample.shared.parts.first { $0.name == name })
        for type in [part.type, nil] {
            let loose = Sample.Part(name: name, type: type, text: part.text)
            #expect(try Self.changes(Sample.workbook(parts: [loose]), as: "budget.xlsx").first?.kind == .editRecord)
        }
    }

    /// It has a number for each session and a time, but nothing that says who it was.
    @Test func sessionNumbersNameNobody() throws {
        #expect(try Self.changes(Sample.deck(links: [Sample.revisionsLink], parts: [Sample.revisions]), as: "pitch.pptx").isEmpty)
    }

    @Test func aRecordThisVersionDoesNotKnowIsAnError() throws {
        let sample = Sample.shared.changing("xl/revisions/revisionHeaders.xml") { $0.text = "<diary xmlns=\"\(Sample.excel)\"/>" }
        #expect(ChangeHistory.read(try sample.write(as: "budget.xlsx")) == nil)
    }

    // MARK: Removing it

    /// Excel writes " - " between a person's name and its words for the view. A name can have one of its own.
    @Test func aViewCountsAsSomeoneInTheLogOnlyByTheWholeName() throws {
        let people = ["Al", "Alice Roe", "Al Roe", "Al - Sales", "Jo - Sales"]
        let views = people.enumerated().map { Sample.workbookView("\($1) - Personal View", id: "{V\($0)}") }.joined()
        let sample = Sample.workbook(ending: Sample.workbookViews(views), links: Sample.logLinks,
                                     parts: Sample.log(savedBy: [("Al", "2026-03-02T09:30:00"), ("Jo - Sales", "2026-03-03T09:30:00")]))
        let editors = try OfficeReview(bytes: sample.bytes()).changes.filter { $0.kind == .editRecord }.map(\.author)
        #expect(editors == ["Al", "Jo - Sales", "Alice Roe - Personal View", "Al Roe - Personal View", "Al - Sales - Personal View"])
    }

    @Test func theLogLeavesWithItsLinksListingsAndViews() throws {
        let result = try Self.clean(.shared, "xlsx")
        #expect(result.removed == ["xl/revisions/revisionHeaders.xml", "xl/revisions/_rels/revisionHeaders.xml.rels", "xl/revisions/revisionLog1.xml",
                                   "xl/revisions/revisionLog2.xml", "xl/revisions/revisionLog3.xml", "xl/revisions/userNames.xml"])
        #expect(result.changed == ["[Content_Types].xml", "xl/_rels/workbook.xml.rels", "xl/workbook.xml", Sample.sheetName(1)])
        #expect(try !Self.text("[Content_Types].xml", in: result.file).contains("revisions"))
        let plain = Sample.workbook()
        for name in ["xl/workbook.xml", Sample.sheetName(1)] {
            let part = try #require(plain.parts.first { $0.name == name })
            #expect(try Self.text(name, in: result.file) == Sample.declaration + part.text, "nothing but the views is cut")
        }
    }

    /// Excel refuses a file in which a sheet has a view that the workbook doesn't list.
    @Test func aViewTheAuthorMadeStaysOnEverySheet() throws {
        let own = Sample.workbookView("For printing", id: "{V2}", isPersonal: false)
        let sheet = Sample.Sheet(name: "Quote", ending: Sample.sheetViews(Sample.sheetView() + Sample.sheetView("{V2}")))
        let sample = Sample.workbook([sheet, .init(name: "Costs", ending: Sample.sheetViews(Sample.sheetView(Sample.viewID.lowercased())))],
                                     ending: Sample.workbookViews(Sample.workbookView("Priya Nair - Personal View") + own))
        let result = try Self.clean(sample, "xlsx")
        #expect(result.removed.isEmpty && result.changed == ["xl/workbook.xml", Sample.sheetName(1), Sample.sheetName(2)])
        #expect(try Self.text("xl/workbook.xml", in: result.file).contains(Sample.workbookViews(own)))
        #expect(try Self.text(Sample.sheetName(1), in: result.file).contains(Sample.sheetViews(Sample.sheetView("{V2}"))))
        #expect(try !Self.text(Sample.sheetName(2), in: result.file).contains("customSheetView"))
    }

    /// Each view has print settings of its own, in a part that names the printer.
    @Test func whatOnlyAPersonalViewUsedLeavesWithIt() throws {
        let settings = { (number: Int) in Sample.Link(id: "p\(number)", type: "printerSettings", target: "../printerSettings/printerSettings\(number).bin") }
        let setup = { (number: Int) in "<pageSetup r:id=\"p\(number)\"/>" }
        let sample = Sample.workbook([.init(name: "Quote", links: [settings(1), settings(2)],
                                            ending: Sample.sheetViews(Sample.sheetView(holding: setup(2))) + setup(1))],
                                     ending: Sample.workbookViews(Sample.workbookView("Priya Nair - Personal View")),
                                     parts: [1, 2].map { .init(name: "xl/printerSettings/printerSettings\($0).bin", type: nil, text: "Printer \($0)") })
        let result = try Self.clean(sample, "xlsx")
        #expect(result.removed == ["xl/printerSettings/printerSettings2.bin"])
        #expect(try Self.text("xl/worksheets/_rels/sheet1.xml.rels", in: result.file).contains("printerSettings1.bin"))
    }

    @Test func powerPointsRecordLeavesAndTheSessionNumbersStay() throws {
        let result = try Self.clean(.edited, "pptx")
        #expect(result.removed == ["ppt/changesInfos/changesInfo1.xml"])
        #expect(result.changed == ["[Content_Types].xml", "ppt/_rels/presentation.xml.rels"])
        #expect(try Self.text("ppt/_rels/presentation.xml.rels", in: result.file).contains("revisionInfo.xml"))
    }

    /// Comments and their boxes, the log and the views, all at once.
    @Test func commentsAndRecordsLeaveTogether() throws {
        let sheet = Sample.Sheet(name: "Quote", links: [Sample.commentsLink, Sample.drawingLink], ending: Sample.sheetViews(Sample.sheetView()))
        let sample = Sample.workbook([sheet], ending: Sample.workbookViews(Sample.workbookView("Priya Nair - Personal View")), links: Sample.logLinks,
                                     parts: Sample.log(savedBy: [("Priya Nair", "2026-03-03T10:15:30")]) + [
                                         Sample.comments(Sample.comment("A1", "We can accept 34000")), Sample.drawing(Sample.box() + Sample.button),
                                     ])
        #expect(try Self.changes(sample, as: "budget.xlsx").map(\.kind) == [.comment, .editRecord])
        let result = try Self.clean(sample, "xlsx")
        #expect(result.removed.contains("xl/comments1.xml") && result.removed.contains("xl/revisions/revisionHeaders.xml"))
        #expect(try Self.text("xl/drawings/vmlDrawing1.vml", in: result.file) == Sample.drawing(Sample.button).text)
        for name in result.file.entries.map(\.name) {
            let text = try Self.text(name, in: result.file)
            #expect(!["Priya", "Marcus", "34000"].contains(where: text.contains), "\(name) still has a name or a comment")
        }
    }

    // MARK: What is said about it

    /// The reading by a model gets each change as a sentence. "Added nothing" would be wrong here.
    @Test func theEvidenceSaysWhoEdited() throws {
        let evidence = Evidence(history: try OfficeReview(bytes: Sample.edited.bytes()).history, details: [])
        #expect(evidence.changes.map(\.value) == ["last recorded edit by Priya Nair on 2026-03-03T10:15:30Z"])
    }
}
