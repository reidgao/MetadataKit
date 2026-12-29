import Foundation
import Testing
@testable import MetadataKit

/// Rows, columns and names that a workbook doesn't show, though whatever is in them is in the file. What counts as
/// hidden follows what Excel 16 does with the same markup.
@Suite struct HiddenContentTests {
    private typealias Sample = OfficeSample

    private static func hidden(_ sample: OfficeSample) throws -> [HiddenItem] { try HiddenItem.read(sample.write(as: "budget.xlsx")) }

    /// The hidden items of a workbook with this one sheet.
    private static func hidden(opening: String = "", rows: String) throws -> [HiddenItem] {
        try hidden(Sample.workbook([.init(name: "Quote", opening: opening, rows: rows)]))
    }

    private static func rows(_ count: Int, on sheet: Int = 1, _ name: String = "Quote") -> HiddenItem {
        HiddenItem(kind: .hiddenRow, number: sheet, name: name, count: count)
    }
    private static func columns(_ count: Int, on sheet: Int = 1, _ name: String = "Quote") -> HiddenItem {
        HiddenItem(kind: .hiddenColumn, number: sheet, name: name, count: count)
    }

    /// A row with a number in each of the given columns.
    private static func row(_ number: Int, _ attributes: String = "", in columns: String = "A") -> String {
        "<row r=\"\(number)\"\(attributes)>\(columns.map { "<c r=\"\($0)\(number)\"><v>34000</v></c>" }.joined())</row>"
    }

    // MARK: Rows and columns

    @Test func hiddenRowsAndColumnsAreCountedForEachSheet() throws {
        let sample = Sample.workbook([
            .init(name: "Quote", opening: "<cols><col min=\"2\" max=\"3\" width=\"9\" hidden=\"1\"/></cols>",
                  rows: Self.row(1, in: "ABCD") + Self.row(2, " hidden=\"1\"") + Self.row(3, " hidden=\"1\"")),
            .init(name: "Plain"),
            .init(name: "Costs", rows: Self.row(1) + Self.row(7, " hidden=\"1\"")),
        ])
        #expect(try Self.hidden(sample) == [Self.rows(2), Self.columns(2), Self.rows(1, on: 3, "Costs")])
    }

    /// Excel doesn't show a row that is less than a pixel high, whether or not it is marked as hidden.
    @Test(arguments: [(" hidden=\"1\"", 1), (" hidden=\"true\"", 1), (" hidden = '1'", 1), (" ht=\"0\" customHeight=\"1\"", 1),
                      (" ht='0.5' customHeight='true'", 1), (" ht=\".5\" customHeight=\"1\"", 1), ("\nht = \"0\" customHeight=\"1\"", 1),
                      (" ht=\"1E-3\" customHeight=\"1\"", 1), (" xml:lang=\"1>2\" hidden=\"1\"", 1), (" xml:lang='1>2' ht='0' customHeight='1'", 1),
                      (" hidden=\"0\"", 0), (" hidden=\"false\" ht=\"12.8\"", 0), (" ht=\"0\"", 0), (" ht=\"0.75\" customHeight=\"1\"", 0),
                      (" collapsed=\"1\"", 0)])
    func howARowIsHidden(attributes: String, count: Int) throws {
        #expect(try Self.hidden(rows: Self.row(1) + Self.row(2, attributes)) == (count > 0 ? [Self.rows(count)] : []))
    }

    /// The same goes for a column that is less than a pixel wide or gives no width.
    @Test(arguments: [(" width=\"9\" hidden=\"1\"", 1), (" width=\"9\" hidden=\"true\"", 1), (" width=\"0\"", 1), (" width=\"0.05\" customWidth=\"1\"", 1),
                      ("", 1), (" width=\"9\"", 0), (" width=\"9\" hidden=\"0\"", 0), (" width=\"0.1\" customWidth=\"1\"", 0)])
    func howAColumnIsHidden(attributes: String, count: Int) throws {
        let found = try Self.hidden(opening: "<cols><col min=\"2\" max=\"2\"\(attributes)/></cols>", rows: Self.row(1, in: "ABC"))
        #expect(found == (count > 0 ? [Self.columns(count)] : []))
    }

    /// Hiding everything beside a form can leave a default width of nothing, which holds for each column not listed.
    @Test func aDefaultWidthOfNothingHidesTheOtherColumns() throws {
        let form = "<sheetFormatPr defaultColWidth=\"0\" defaultRowHeight=\"15\" zeroHeight=\"1\"/><cols><col min=\"1\" max=\"2\" width=\"9\"/></cols>"
        #expect(try Self.hidden(opening: form, rows: Self.row(1, in: "ABCD")) == [Self.columns(2)])
        #expect(try Self.hidden(opening: form, rows: Self.row(1, in: "AB")).isEmpty)
        #expect(try Self.hidden(opening: "<sheetFormatPr baseColWidth=\"0\" defaultRowHeight=\"0\"/>", rows: Self.row(1, in: "AB")).isEmpty)
    }

    /// Many templates hide every row and column they don't use. Nothing is in there for anyone to find.
    @Test func whatHoldsNothingIsNotReported() throws {
        let empty = "<row r=\"2\" hidden=\"1\"><c r=\"A2\" s=\"3\"/><c r=\"B2\"><v></v></c></row><row r=\"3\" hidden=\"1\"/>"
        #expect(try Self.hidden(opening: "<cols><col min=\"3\" max=\"16384\" width=\"0\" hidden=\"1\" customWidth=\"1\"/></cols>",
                                rows: Self.row(1, in: "AB") + empty + "<row r=\"4\"><c r=\"C4\" s=\"3\"/></row>").isEmpty)
    }

    @Test(arguments: ["<c r=\"B2\" t=\"inlineStr\"><is><r><t>Margin</t></r></is></c>", "<c r=\"B2\" t=\"e\"><v>#REF!</v></c>",
                      "<c r=\"B2\"><f t=\"shared\" si=\"0\"/></c>", "<c><v>1</v></c><c><v>2</v></c>"])
    func whatCountsAsSomething(cells: String) throws {
        let found = try Self.hidden(opening: "<cols><col min=\"2\" max=\"2\" hidden=\"1\"/></cols>", rows: "<row hidden=\"1\">\(cells)</row>")
        #expect(found == [Self.rows(1), Self.columns(1)], "a cell without an address follows the one before it")
    }

    /// The file marks them exactly as it marks rows hidden by hand, and what is in them is just as much in the file.
    @Test func rowsHiddenByAFilterCount() throws {
        let sample = Sample.workbook([.init(
            name: "Quote", opening: "<sheetPr filterMode=\"1\"/>", rows: Self.row(1) + Self.row(2, " hidden=\"1\"") + Self.row(3),
            ending: "<autoFilter ref=\"A1:A3\"><filterColumn colId=\"0\"><filters><filter val=\"39000\"/></filters></filterColumn></autoFilter>")])
        #expect(try Self.hidden(sample) == [Self.rows(1)])
    }

    /// Other programs put a prefix before every name, and the format allows a second encoding.
    @Test func aSheetWrittenInAnotherWayIsReadToo() throws {
        let rows = "<x:row r=\"1\" hidden=\"1\"><x:c r=\"A1\"><x:v>1</x:v></x:c></x:row>"
        let sheet = "<x:worksheet xmlns:x=\"\(Sample.excel)\"><x:sheetData>\(rows)</x:sheetData></x:worksheet>"
        #expect(try Self.hidden(Sample.workbook().changing(Sample.sheetName(1)) { $0.text = sheet }) == [Self.rows(1)])

        let wide = "\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-16\"?>" + sheet
        let bytes = wide.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        #expect(try Self.hidden(Sample.workbook().changing(Sample.sheetName(1)) { $0.bytes = bytes }) == [Self.rows(1)])
    }

    // MARK: Names

    @Test func hiddenNamesAreListed() throws {
        let sample = Sample.names(Sample.definedName("Total", "", means: "Quote!$B$1"), Sample.definedName("Floor"),
                                  Sample.definedName("solver_adj", " localSheetId=\"0\" hidden=\"true\"", means: "Quote!$B$1"),
                                  Sample.definedName("Shown", " hidden=\"0\""))
        #expect(try Self.hidden(sample) == [HiddenItem(kind: .hiddenName, number: 2, name: "Floor"),
                                            HiddenItem(kind: .hiddenName, number: 3, name: "solver_adj")])
    }

    /// Excel hides names of its own for filters, newer functions, imported data and custom views, in files where
    /// nobody hid anything.
    @Test(arguments: ["_xlnm._FilterDatabase", "_xlfn.IFERROR", "_xlchart.v1.0", "ExternalData_1", "Z_5A6B7C8D_9E0F_4A1B_8C2D_3E4F5A6B7C8D_.wvu.PrintArea"])
    func namesExcelHidesByItselfAreLeftOut(name: String) throws {
        #expect(try Self.hidden(Sample.names(Sample.definedName(name, means: "Quote!$A$1:$C$1"))).isEmpty)
    }

    @Test(arguments: ["Z_Secret", "Z_5A6B7C8D_.wvu.PrintArea", "ExternalData_Floor", "Old_ExternalData_1", "xlnm", "_Key1"])
    func namesThatOnlyLookLikeThoseAreListed(name: String) throws {
        #expect(try Self.hidden(Sample.names(Sample.definedName(name))).map(\.name) == [name])
    }

    // MARK: What is said about them

    @Test func eachOneCanBeToldApart() throws {
        let sample = Sample.workbook([.init(name: "Margins", state: "hidden", opening: "<cols><col min=\"1\" max=\"1\" hidden=\"1\"/></cols>",
                                            rows: Self.row(1, " hidden=\"1\""))],
                                     ending: "<definedNames>\(Sample.definedName("Floor"))</definedNames>")
        let found = try Self.hidden(sample)
        #expect(found.map(\.kind) == [.hiddenSheet, .hiddenRow, .hiddenColumn, .hiddenName])
        #expect(Set(found.map(\.id)).count == 4, "a list needs them apart, though all have the number 1")
    }

    // MARK: Files that can't be read

    /// The last column is XFD.
    @Test func aCellPastTheLastColumnIsAnError() throws {
        let hiding = "<cols><col min=\"16384\" max=\"16384\" width=\"9\" hidden=\"1\"/></cols>"
        let last = "<c r=\"XFD1\"><v>1</v></c>"
        #expect(try Self.hidden(opening: hiding, rows: "<row r=\"1\">\(last)</row>") == [Self.columns(1)])
        for cells in ["<c r=\"XFE1\"/>", last + "<c/>"] {
            #expect(throws: MetadataError.self) { try Self.hidden(opening: hiding, rows: "<row r=\"1\">\(cells)</row>") }
        }
    }

    /// Nobody can say what is hidden in a sheet that isn't there or can't be read.
    @Test func aSheetThatCannotBeReadIsAnError() throws {
        let sample = Sample.workbook([.init(name: "Quote"), .init(name: "Costs", rows: Self.row(1, " hidden=\"1\""))])
        let without = OfficeSample(parts: sample.parts.filter { $0.name != Sample.sheetName(2) })
        #expect(throws: MetadataError.self) { try Self.hidden(without) }
        #expect(throws: MetadataError.self) { try Self.hidden(sample.changing(Sample.sheetName(2)) { $0.text = String($0.text.dropLast(20)) }) }
    }

    /// A sheet has 16,384 columns. Looking through a list of millions for each cell would never end.
    @Test func moreColumnsThanASheetHasAreAnError() throws {
        let list = { "<cols>\(String(repeating: "<col min=\"1\" max=\"1\" hidden=\"1\"/>", count: $0))</cols>" }
        #expect(try Self.hidden(opening: list(16_384), rows: Self.row(1)) == [Self.columns(1)])
        #expect(throws: MetadataError.self) { try Self.hidden(opening: list(16_385), rows: Self.row(1)) }
    }

    /// Ten such lines, each repeating the one before ten times, fill all memory.
    @Test func entitiesInASheetAreNotExpanded() throws {
        let sample = Sample.workbook([.init(name: "Quote", rows: "<row hidden=\"1\"><c><v>&b;</v></c></row>")])
        let lines = "<!DOCTYPE worksheet [<!ENTITY a \"1\"><!ENTITY b \"&a;&a;\">]>"
        #expect(throws: MetadataError.self) { try Self.hidden(sample.changing(Sample.sheetName(1)) { $0.text = lines + $0.text }) }
    }
}
