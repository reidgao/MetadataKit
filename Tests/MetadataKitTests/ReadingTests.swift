import Foundation
import Testing
@testable import MetadataKit

/// The parts of Apple Intelligence readings that work without the model: which fields it sees, how they are
/// numbered, and which of its sentences survive the check against the fields they cite.
@Suite struct ReadingTests {
    private static func field(_ group: String, _ name: String, _ value: String) -> Field {
        Field(id: FieldID(group: group, name: name), value: value, isEditable: true, isDeletable: true)
    }

    private static let plain: @Sendable (Field) -> String = { $0.label.spacedWordsForTests }

    // MARK: Fact sheet

    @Test func factsAreNumberedInOrderWithinTheBudget() {
        let fields = [Self.field("XMP", "Creator", "Jane Roe"), Self.field("IFD0", "Make", "FUJIFILM"),
                      Self.field("IFD0", "Model", String(repeating: "x", count: 400))]
        let sheet = FactSheet.make(fileName: "a.jpg", fields: fields, namer: Self.plain, budget: 200)
        #expect(sheet.facts.map(\.id) == ["F1", "F2"])
        #expect(sheet.text.contains("F1 Creator [XMP:Creator]: Jane Roe"))
        #expect(sheet.text.contains("File name: a.jpg"))
        #expect(sheet.omitted == 1)
        #expect(sheet.fact("F2")?.field.id.name == "Make")
        #expect(sheet.fact("F2 Make [IFD0:Make]: FUJIFILM")?.field.id.name == "Make")
        #expect(sheet.fact("F21")?.field == nil)
        #expect(sheet.fact("F9") == nil)
    }

    /// "7" edit time would be read as hours as easily as minutes.
    @Test func numbersCarryTheirUnits() {
        let sheet = FactSheet.make(fileName: "a.docx", fields: [Self.field("XML", "TotalEditTime", "7")], namer: Self.plain, budget: 500)
        #expect(sheet.facts.first?.value == "7 minutes")
    }

    @Test func emptyAndBinaryValuesAreLeftOut() {
        let fields = [Self.field("XMP", "Title", ""), Self.field("IFD1", "ThumbnailImage", "(Binary data 5 bytes, use -b option to extract)"),
                      Self.field("XMP", "Creator", "Jane")]
        let sheet = FactSheet.make(fileName: "a.jpg", fields: fields, namer: Self.plain, budget: 1000)
        #expect(sheet.facts.map(\.field.id.name) == ["ThumbnailImage", "Creator"])
        #expect(sheet.text.contains("(embedded binary data)"))
    }

    @Test func questionWordsBringMatchingFieldsFirst() {
        let fields = [Self.field("IFD0", "Make", "FUJIFILM"), Self.field("XMP", "Creator", "Jane"), Self.field("IPTC", "City", "Kingston")]
        let names: @Sendable (Field) -> String = { ["Creator": "作者", "Make": "设备厂商", "City": "城市"][$0.id.name] ?? $0.label }
        let ranked = FactSheet.rank(fields, for: "这个文件的作者是谁？", namer: names)
        #expect(ranked.first?.id.name == "Creator")
        let city = FactSheet.rank(fields, for: "Where was it taken, which city?", namer: Self.plain)
        #expect(city.first?.id.name == "City")
    }

    // MARK: Grounding

    private static let sheet = FactSheet.make(fileName: "ExifTool.jpg", fields: [
        field("IFD0", "Artist", "Phil Harvey"), field("IFD0", "Make", "FUJIFILM"), field("IFD0", "Model", "FinePix2400Zoom"),
        field("IFD0", "ModifyDate", "2004:02:26 09:36:46"), field("IFD0", "Software", "Adobe Photoshop 7.0"),
    ], namer: plain, budget: 2000)

    private static func claim(_ text: String, _ kind: Claim.Kind = .fact, _ sources: [String]) -> Claim.Draft {
        Claim.Draft(text: text, kind: kind, sources: sources)
    }

    @Test(arguments: [
        ("照片由 Phil Harvey 用 FUJIFILM FinePix2400Zoom 拍摄。", ["F1", "F2", "F3"], "zh-Hans"),
        ("它在 2004年2月26日 9:36 修改过。", ["F4"], "zh-Hans"),
        ("软件是‘Adobe Photoshop 7.0’。", ["F5"], "zh-Hans"),
        ("Model FinePix2400Zoom，第 2400 号。", ["F3"], "zh-Hans"),
        ("Adobe Photoshop 7.0 で編集されました。", ["F5"], "ja"),
        ("The photo was taken by Phil Harvey on 26 February 2004.", ["F1", "F4"], "en"),
        ("Das Foto wurde mit einer Kamera von FUJIFILM aufgenommen.", ["F2"], "de"),
    ])
    func supportedSentencesStay(text: String, sources: [String], language: String) {
        let checked = Grounding.check(Self.claim(text, .fact, sources), against: Self.sheet, language: language)
        #expect(checked != nil, "\(text)")
        #expect(checked?.sources.map(\.id) == sources)
    }

    @Test(arguments: [
        ("照片由 John Smith 拍摄。", ["F1"], "zh-Hans"),             // a name that is not in the cited fact
        ("它在 2005 年修改过。", ["F4"], "zh-Hans"),                  // a year that is not there
        ("用 FUJIFILM 拍摄。", ["F1"], "zh-Hans"),                  // true, but not what the cited fact says
        ("The photo was taken in Paris.", ["F1"], "en"),           // a place from nowhere
        ("Bearbeitet mit Photoshop CS6.", ["F5"], "de"),           // a version from nowhere
        ("照片由 Phil Harvey 拍摄。", ["F7"], "zh-Hans"),            // cites a fact that does not exist
        ("照片由 Phil Harvey 拍摄。", [], "zh-Hans"),                // cites nothing
        ("照片的作者是菲尔·哈维。", ["F1"], "zh-Hans"),               // a name transliterated
    ])
    func unsupportedSentencesAreDropped(text: String, sources: [String], language: String) {
        #expect(Grounding.check(Self.claim(text, .inference, sources), against: Self.sheet, language: language) == nil, "\(text)")
    }

    @Test func factIDsInTheTextDoNotCount() {
        let checked = Grounding.check(Self.claim("Made by Phil Harvey (F1).", .fact, ["F1"]), against: Self.sheet, language: "en")
        #expect(checked?.text == "Made by Phil Harvey.")
    }

    @Test func aBareValueIsShownAsItsField() {
        let checked = Grounding.check(Self.claim("FinePix2400Zoom", .inference, ["F3"]), against: Self.sheet, language: "zh-Hans")
        #expect(checked?.text == "Model：FinePix2400Zoom")
        #expect(checked?.kind == .fact)
    }

    @Test func formatLeftoversAreCut() {
        let checked = Grounding.check(Self.claim("署名 Phil Harvey 是作者。}]}]}```", .fact, ["F1"]), against: Self.sheet, language: "zh-Hans")
        #expect(checked?.text == "署名 Phil Harvey 是作者。")
        let comma = Grounding.check(Self.claim("Phil Harvey 修改了它。}}],", .fact, ["F1"]), against: Self.sheet, language: "zh-Hans")
        #expect(comma?.text == "Phil Harvey 修改了它。")
        let brace = Grounding.check(Self.claim("Phil Harvey 修改了它。}}], {", .fact, ["F1"]), against: Self.sheet, language: "zh-Hans")
        #expect(brace?.text == "Phil Harvey 修改了它。")
        let brackets = Grounding.check(Self.claim("文件于 [2004-02-26 09:36:46] 修改。", .fact, ["F4"]), against: Self.sheet, language: "zh-Hans")
        #expect(brackets?.text == "文件于 2004-02-26 09:36:46 修改。")
    }

    /// Models cite more fields than they use; one name kept as written is enough.
    @Test func overCitedNamesAreFine() {
        let checked = Grounding.check(Self.claim("这个文件是由 Phil Harvey 制作的。", .fact, ["F1", "F2"]), against: Self.sheet, language: "zh-Hans")
        #expect(checked != nil)
    }

    // MARK: Topics

    @Test func photoTopics() async throws {
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        let topics = Topic.available(in: s)
        #expect(Set(topics).isSuperset(of: [.origin, .history, .capture, .location]))
        let location = Topic.location.fields(in: s).map(\.id.name)
        #expect(location.contains("City") && location.contains("Country-PrimaryLocationName"))
        let capture = Topic.capture.fields(in: s).map(\.id.name)
        #expect(capture.prefix(4).contains("Make") || capture.prefix(4).contains("Model"))
    }

    @Test func documentTopics() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        let topics = Set(Topic.available(in: s))
        #expect(topics.isSuperset(of: [.origin, .history, .content]))
        #expect(!topics.contains(.location))
        #expect(!topics.contains(.capture))
    }

    /// The history reading sees the dated fields oldest first, so the model does not have to sort dates.
    @Test func historyIsInTimeOrder() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        let dated = Topic.history.fields(in: s).filter { $0.kind == .date }.compactMap { DateText.parse($0.value) }
        #expect(dated.count >= 3)
        #expect(dated == dated.sorted())
    }

    /// The timeline is exact: built from the fields, grouped by moment, oldest first.
    @Test func timelineGroupsMomentsInOrder() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        let events = Timeline.events(in: s)
        #expect(events.count >= 3)
        #expect(events.map(\.date) == events.map(\.date).sorted())
        #expect(Set(events.map(\.date)).count == events.count, "one event per moment")
        #expect(events.contains { $0.fields.contains { $0.id.name == "CreateDate" } })
    }

    @Test func aBareValueIsLeftOutOfReadings() {
        #expect(Grounding.check(Self.claim("2004-02-26 09:36:46", .fact, ["F4"]), against: Self.sheet, language: "zh-Hans", bareValues: .drop) == nil)
    }

    @Test func promptsCarryTheRules() {
        let rules = Explainer.instructions(language: "Chinese, Simplified (简体中文)")
        #expect(rules.contains("Chinese, Simplified (简体中文)"))
        #expect(rules.contains("never translate or transliterate"))
        #expect(Topic.allCases.allSatisfy { !$0.task.isEmpty })
    }
}

private extension String {
    var spacedWordsForTests: String { self }
}
