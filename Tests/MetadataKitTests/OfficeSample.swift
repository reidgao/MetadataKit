import Foundation
import Testing
@testable import MetadataKit

/// Small Excel and PowerPoint files written part by part, so each test shows exactly what its file holds.
struct OfficeSample: Sendable, CustomTestStringConvertible {
    var testDescription: String { "\(parts.count) parts" }

    struct Link: Sendable {
        let id: String
        /// The whole address, or the last word of one of Office's own relationship types.
        let type: String
        let target: String
        var isExternal = false
    }

    struct Part: Sendable {
        var name: String
        /// Its entry in [Content_Types].xml; parts without one only have their file extension.
        var type: String?
        var text: String
        var links: [Link] = []
        /// Written as they are in place of `text`.
        var bytes: [UInt8]?
    }

    var parts: [Part]

    func with(_ extra: Part...) -> OfficeSample { OfficeSample(parts: parts + extra) }

    /// The same file with one part changed.
    func changing(_ name: String, _ change: (inout Part) -> Void) -> OfficeSample {
        OfficeSample(parts: parts.map { part in
            guard part.name == name else { return part }
            var changed = part
            change(&changed)
            return changed
        })
    }

    /// The same file with a digital signature, the way Office adds one.
    var signed: OfficeSample {
        let signatures = "http://schemas.openxmlformats.org/package/2006/relationships/digital-signature/"
        let type = "application/vnd.openxmlformats-package.digital-signature-"
        return changing(Self.package) { $0.links.append(Link(id: "sig", type: signatures + "origin", target: "_xmlsignatures/origin.sigs")) }
            .with(Part(name: "_xmlsignatures/origin.sigs", type: type + "origin", text: "",
                       links: [Link(id: "s1", type: signatures + "signature", target: "sig1.xml")]),
                  Part(name: "_xmlsignatures/sig1.xml", type: type + "xmlsignature+xml",
                       text: "<Signature xmlns=\"http://www.w3.org/2000/09/xmldsig#\"/>"))
    }

    /// A presentation with the given file in it, the way Office keeps a table or chart that came from Excel.
    static func deck(embedding file: [UInt8], as type: String = "package") -> OfficeSample {
        deck([Slide(title: "Plan", links: [Link(id: "e1", type: type, target: "../embeddings/sheet1.xlsx")])],
             parts: [Part(name: "ppt/embeddings/sheet1.xlsx", type: office + "spreadsheetml.sheet", text: "", bytes: file)])
    }

    // MARK: Writing

    func bytes() throws -> [UInt8] {
        var files: [String: [UInt8]] = [:]
        for part in parts where part.name != Self.package {
            files[part.name] = part.bytes ?? Array((part.name.hasSuffix(".vml") ? part.text : Self.declaration + part.text).utf8)
        }
        for part in parts where !part.links.isEmpty { files[Self.linksName(part.name)] = Array(Self.links(part.links).utf8) }
        files["[Content_Types].xml"] = Array(types.utf8)
        return try ZipArchive(bytes: Self.emptyZip).patched(files)
    }

    /// Writes the file into a folder of its own.
    func write(as name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(bytes()).write(to: url)
        return url
    }

    private var types: String {
        let overrides = parts.compactMap { part in
            part.type.map { "<Override PartName=\"/\(part.name)\" ContentType=\"\($0)\"/>" }
        }
        return Self.declaration + """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Default Extension="png" ContentType="image/png"/>\
        <Default Extension="vml" ContentType="application/vnd.openxmlformats-officedocument.vmlDrawing"/>\
        \(overrides.joined())</Types>
        """
    }

    private static func links(_ links: [Link]) -> String {
        declaration + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" + links.map {
            let type = $0.type.contains("/") ? $0.type : relationships + "/" + $0.type
            return "<Relationship Id=\"\($0.id)\" Type=\"\(type)\" Target=\"\($0.target)\"\($0.isExternal ? " TargetMode=\"External\"" : "")/>"
        }.joined() + "</Relationships>"
    }

    /// The other encoding the format allows.
    static func utf16(_ text: String) -> [UInt8] {
        "\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-16\"?>\(text)".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    static func linksName(_ part: String) -> String {
        let path = part as NSString
        let folder = path.deletingLastPathComponent
        return (folder.isEmpty ? "" : folder + "/") + "_rels/" + path.lastPathComponent + ".rels"
    }

    // MARK: Names

    /// Stands for the package itself, whose links are in _rels/.rels.
    static let package = ""
    static let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    static let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let excel = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    static let threads = "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments"
    static let powerPoint = "http://schemas.openxmlformats.org/presentationml/2006/main"
    static let modern = "http://schemas.microsoft.com/office/powerpoint/2018/8/main"
    static let drawing = "http://schemas.openxmlformats.org/drawingml/2006/main"
    static let slideSpaces = "xmlns:a=\"\(drawing)\" xmlns:r=\"\(relationships)\" xmlns:p=\"\(powerPoint)\""
    static let office = "application/vnd.openxmlformats-officedocument."
    private static let emptyZip: [UInt8] = [0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)

    // MARK: Workbooks

    struct Sheet: Sendable {
        let name: String
        var state: String?
        var links: [Link] = []
        /// What comes before the rows, such as the columns' widths.
        var opening = ""
        var rows = """
        <row r="1"><c r="A1" t="inlineStr"><is><t>Total</t></is></c><c r="B1"><v>39000</v></c><c r="C1"><f>B1*2</f><v>78000</v></c></row>
        """
        var ending = ""
    }

    static func sheetName(_ number: Int) -> String { "xl/worksheets/sheet\(number).xml" }

    static func workbook(_ sheets: [Sheet] = [Sheet(name: "Quote")], ending: String = "", links: [Link] = [], parts extra: [Part] = []) -> OfficeSample {
        let list = sheets.enumerated().map { index, sheet in
            let state = sheet.state.map { " state=\"\($0)\"" } ?? ""
            return "<sheet name=\"\(sheet.name)\" sheetId=\"\(index + 1)\"\(state) r:id=\"s\(index + 1)\"/>"
        }
        let book = Part(name: "xl/workbook.xml", type: office + "spreadsheetml.sheet.main+xml",
                        text: "<workbook xmlns=\"\(excel)\" xmlns:r=\"\(relationships)\"><sheets>\(list.joined())</sheets>\(ending)</workbook>",
                        links: sheets.indices.map { Link(id: "s\($0 + 1)", type: "worksheet", target: "worksheets/sheet\($0 + 1).xml") } + links)
        let pages = sheets.enumerated().map { index, sheet in
            Part(name: sheetName(index + 1), type: office + "spreadsheetml.worksheet+xml", text: """
            <worksheet xmlns="\(excel)" xmlns:r="\(relationships)">\(sheet.opening)<sheetData>\(sheet.rows)</sheetData>\(sheet.ending)</worksheet>
            """, links: sheet.links)
        }
        return OfficeSample(parts: [start(book.name), book] + pages + extra)
    }

    static func comments(_ list: String, name: String = "xl/comments1.xml", authors: [String] = ["Marcus Wu"]) -> Part {
        Part(name: name, type: office + "spreadsheetml.comments+xml", text: """
        <comments xmlns="\(excel)"><authors>\(authors.map { "<author>\($0)</author>" }.joined())</authors>\
        <commentList>\(list)</commentList></comments>
        """)
    }

    static func comment(_ cell: String, _ text: String, author: Int = 0) -> String {
        "<comment ref=\"\(cell)\" authorId=\"\(author)\"><text><r><t xml:space=\"preserve\">\(text)</t></r></text></comment>"
    }

    static let commentsLink = Link(id: "c1", type: "comments", target: "../comments1.xml")

    /// One sheet with one ordinary comment.
    static let commented = workbook([Sheet(name: "Quote", links: [commentsLink])], parts: [comments(comment("A1", "We can accept 34000"))])

    static let threadID = "{AAAAAAAA-0000-4000-8000-000000000001}"

    /// One thread with a reply, the way Excel saves it: the thread itself, the people in it, and a placeholder
    /// comment for versions that don't know threads.
    static let threaded = workbook(
        [Sheet(name: "Quote", links: [commentsLink, Link(id: "t1", type: "http://schemas.microsoft.com/office/2017/10/relationships/threadedComment",
                                                         target: "../threadedComments/threadedComment1.xml")])],
        links: [Link(id: "p1", type: "http://schemas.microsoft.com/office/2017/10/relationships/person", target: "persons/person.xml")],
        parts: [
            comments(comment("B1", "[Threaded comment] Your version of Excel allows you to read this. Comment: Keep the floor"),
                     authors: ["tc=\(threadID)"]),
            Part(name: "xl/threadedComments/threadedComment1.xml", type: "application/vnd.ms-excel.threadedcomments+xml", text: """
            <ThreadedComments xmlns="\(threads)">\
            <threadedComment ref="B1" dT="2026-03-03T10:15:30.12" personId="{P1}" id="\(threadID)"><text>Keep the floor at 34000</text></threadedComment>\
            <threadedComment ref="B1" dT="2026-03-03T11:00:00.00" personId="{P2}" id="{T2}" parentId="\(threadID)"><text>Agreed</text></threadedComment>\
            </ThreadedComments>
            """),
            Part(name: "xl/persons/person.xml", type: "application/vnd.ms-excel.person+xml", text: """
            <personList xmlns="\(threads)"><person displayName="Priya Nair" id="{P1}" userId="priya@example.com" providerId="None"/>\
            <person displayName="Marcus Wu" id="{P2}" userId="marcus@example.com" providerId="None"/>\
            <person displayName="Olga Brandt" id="{P3}" userId="olga@example.com" providerId="None"/></personList>
            """),
        ])

    /// A name for a cell, a value or a formula. Those with ` hidden="1"` aren't in Excel's Name Manager.
    static func definedName(_ name: String, _ attributes: String = " hidden=\"1\"", means value: String = "0.35") -> String {
        "<definedName name=\"\(name)\"\(attributes)>\(value)</definedName>"
    }

    static func names(_ list: String...) -> OfficeSample { workbook(ending: "<definedNames>\(list.joined())</definedNames>") }

    static let viewID = "{5A6B7C8D-9E0F-4A1B-8C2D-3E4F5A6B7C8D}"

    /// How a workbook looks to one person. Excel gives everyone who opens a shared workbook a personal one.
    static func workbookViews(_ list: String) -> String { "<customWorkbookViews>\(list)</customWorkbookViews>" }
    static func workbookView(_ name: String, id: String = viewID, isPersonal: Bool = true) -> String {
        "<customWorkbookView name=\"\(name)\" guid=\"\(id)\"\(isPersonal ? " personalView=\"1\"" : "") windowWidth=\"900\" windowHeight=\"600\" activeSheetId=\"1\"/>"
    }
    static func sheetViews(_ list: String) -> String { "<customSheetViews>\(list)</customSheetViews>" }
    static func sheetView(_ id: String = viewID, holding contents: String = "") -> String { "<customSheetView guid=\"\(id)\">\(contents)</customSheetView>" }

    static let logLinks = [Link(id: "h1", type: "revisionHeaders", target: "revisions/revisionHeaders.xml"),
                           Link(id: "u1", type: "usernames", target: "revisions/userNames.xml")]

    /// The log of a shared workbook: who saved it when, and in further parts what each of them changed, with the old values.
    static func log(savedBy people: [(name: String, date: String)]) -> [Part] {
        let headers = people.enumerated().map { index, person in
            "<header guid=\"{H\(index)}\" dateTime=\"\(person.date)\" maxSheetId=\"2\" userName=\"\(person.name)\" r:id=\"l\(index + 1)\"/>"
        }
        let changes = people.indices.map { index in
            Part(name: "xl/revisions/revisionLog\(index + 1).xml", type: office + "spreadsheetml.revisionLog+xml", text: """
            <revisions xmlns="\(excel)"><rcc rId="\(index + 1)" sId="1"><oc r="B1"><v>34000</v></oc><nc r="B1"><v>39000</v></nc></rcc></revisions>
            """)
        }
        let list = Part(name: "xl/revisions/revisionHeaders.xml", type: office + "spreadsheetml.revisionHeaders+xml",
                        text: "<headers xmlns=\"\(excel)\" xmlns:r=\"\(relationships)\" guid=\"{H0}\">\(headers.joined())</headers>",
                        links: people.indices.map { Link(id: "l\($0 + 1)", type: "revisionLog", target: "revisionLog\($0 + 1).xml") })
        return [list] + changes + [Part(name: "xl/revisions/userNames.xml", type: office + "spreadsheetml.userNames+xml",
                                        text: "<users xmlns=\"\(excel)\" count=\"0\"/>")]
    }

    /// A workbook two people have shared, the way Excel saves it.
    static let shared = workbook(
        [Sheet(name: "Quote", ending: sheetViews(sheetView()))], ending: workbookViews(workbookView("Priya Nair - Personal View")), links: logLinks,
        parts: log(savedBy: [("Priya Nair", "2026-03-03T10:15:30"), ("Marcus Wu", "2026-03-04T09:00:00"), ("Priya Nair", "2026-03-05T18:30:00")]))

    // MARK: Comment boxes

    /// Excel draws each comment's box in an older drawing format, next to the sheet's buttons and checkboxes.
    static func drawing(_ shapes: String) -> Part {
        Part(name: "xl/drawings/vmlDrawing1.vml", type: nil, text: """
        <xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" \
        xmlns:x="urn:schemas-microsoft-com:office:excel">\(shapes)</xml>
        """, links: [Link(id: "i1", type: "image", target: "../media/image1.png"), Link(id: "i2", type: "image", target: "../media/image2.png")])
    }

    static let drawingLink = Link(id: "d1", type: "vmlDrawing", target: "../drawings/vmlDrawing1.vml")

    /// Rows and columns are counted from 0.
    static func box(_ text: String = "Marcus Wu", row: String = "0", column: String = "0") -> String {
        """
        <v:shape id="_x0000_s1025" type="#_x0000_t202"><v:fill o:relid="i1" type="frame"/><v:textbox><div>\(text)</div></v:textbox>\
        <x:ClientData ObjectType="Note"><x:Row>\(row)</x:Row><x:Column>\(column)</x:Column></x:ClientData></v:shape>
        """
    }

    static let button = """
    <v:shape id="_x0000_s1026" type="#_x0000_t201"><v:imagedata o:relid="i2"/><v:textbox><div>Recalculate</div></v:textbox>\
    <x:ClientData ObjectType="Button"/></v:shape>
    """

    /// One sheet with a drawing, and with a comment in A1 unless another program took it away.
    static func drawn(_ shapes: String, commented: Bool = true) -> OfficeSample {
        workbook([Sheet(name: "Quote", links: (commented ? [commentsLink] : []) + [drawingLink])],
                 parts: (commented ? [comments(comment("A1", "We can accept 34000"))] : []) + [
                     drawing(shapes),
                     Part(name: "xl/media/image1.png", type: nil, text: "photo in the comment"),
                     Part(name: "xl/media/image2.png", type: nil, text: "picture on the button"),
                 ])
    }

    // MARK: Presentations

    struct Slide: Sendable {
        let title: String
        var attributes = ""
        var links: [Link] = []
        var ending = ""
    }

    static func slideName(_ number: Int) -> String { "ppt/slides/slide\(number).xml" }

    static func shape(_ text: String, placeholder: String? = nil) -> String {
        let kind = placeholder.map { "<p:nvPr><p:ph type=\"\($0)\"/></p:nvPr>" } ?? "<p:nvPr/>"
        return """
        <p:sp><p:nvSpPr><p:cNvPr id="2" name="Shape"/><p:cNvSpPr/>\(kind)</p:nvSpPr><p:spPr/>\
        <p:txBody><a:bodyPr/><a:p><a:r><a:t>\(text)</a:t></a:r></a:p></p:txBody></p:sp>
        """
    }

    static func tree(_ shapes: String) -> String {
        "<p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>\(shapes)</p:spTree></p:cSld>"
    }

    static func deck(_ slides: [Slide] = [Slide(title: "Museum proposal")], links: [Link] = [], parts extra: [Part] = []) -> OfficeSample {
        let list = slides.indices.map { "<p:sldId id=\"\(256 + $0)\" r:id=\"s\($0 + 1)\"/>" }
        let show = Part(name: "ppt/presentation.xml", type: office + "presentationml.presentation.main+xml",
                        text: "<p:presentation \(slideSpaces)><p:sldIdLst>\(list.joined())</p:sldIdLst><p:notesSz cx=\"1\" cy=\"1\"/></p:presentation>",
                        links: slides.indices.map { Link(id: "s\($0 + 1)", type: "slide", target: "slides/slide\($0 + 1).xml") } + links)
        let pages = slides.enumerated().map { index, slide in
            Part(name: slideName(index + 1), type: office + "presentationml.slide+xml",
                 text: "<p:sld \(slideSpaces)\(slide.attributes)>\(tree(shape(slide.title, placeholder: "title")))\(slide.ending)</p:sld>",
                 links: slide.links)
        }
        return OfficeSample(parts: [start(show.name), show] + pages + extra)
    }

    static func notes(_ shapes: String, slide number: Int = 1, links: [Link] = []) -> Part {
        Part(name: "ppt/notesSlides/notesSlide\(number).xml", type: office + "presentationml.notesSlide+xml",
             text: "<p:notes \(slideSpaces)>\(tree(shapes))</p:notes>",
             links: [Link(id: "back", type: "slide", target: "../slides/slide\(number).xml")] + links)
    }

    static func notesLink(_ number: Int = 1) -> Link { Link(id: "n1", type: "notesSlide", target: "../notesSlides/notesSlide\(number).xml") }

    static let authorsLink = Link(id: "a1", type: "commentAuthors", target: "commentAuthors.xml")

    static let authors = Part(name: "ppt/commentAuthors.xml", type: office + "presentationml.commentAuthors+xml", text: """
    <p:cmAuthorLst \(slideSpaces)><p:cmAuthor id="0" name="Marcus Wu" initials="MW" lastIdx="1" clrIdx="0"/></p:cmAuthorLst>
    """)

    static let slideComments = Part(name: "ppt/comments/comment1.xml", type: office + "presentationml.comments+xml", text: """
    <p:cmLst \(slideSpaces)><p:cm authorId="0" dt="2026-03-03T23:00:00" idx="1"><p:pos x="10" y="10"/>\
    <p:text>Finance accepts 34000</p:text></p:cm></p:cmLst>
    """)

    static let slideCommentsLink = Link(id: "c1", type: "comments", target: "../comments/comment1.xml")

    /// One slide with speaker notes.
    static let noted = deck([Slide(title: "Museum proposal", links: [notesLink()])],
                            parts: [notes(shape("Do not mention the delay", placeholder: "body"))])

    /// One slide with one classic comment.
    static let discussed = deck([Slide(title: "Museum proposal", links: [slideCommentsLink])], links: [authorsLink],
                                parts: [authors, slideComments])

    static func body(_ text: String) -> String {
        "<p188:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang=\"en-US\"/><a:t>\(text)</a:t></a:r></a:p></p188:txBody>"
    }

    /// Where a slide mentions its modern comments a second time.
    static let commentMark = """
    <p:ext uri="{6950BFC3-D8DA-4A85-94F7-54DA5524770B}"><p188:commentRel xmlns:p188="\(modern)" r:id="m1"/></p:ext>
    """
    static let otherMark = "<p:ext uri=\"{BB962C8B-B14F-4D97-AF65-F5344CB8AC3E}\"><p14:creationId xmlns:p14=\"http://p14\" val=\"1\"/></p:ext>"

    /// One slide with a modern comment and a reply.
    static func modernDeck(ending: String = "<p:extLst>\(commentMark)\(otherMark)</p:extLst>") -> OfficeSample {
        deck([Slide(title: "Museum proposal", links: [
            Link(id: "m1", type: "http://schemas.microsoft.com/office/2018/10/relationships/comments", target: "../comments/modernComment_100_0.xml"),
        ], ending: ending)], links: [
            Link(id: "a2", type: "http://schemas.microsoft.com/office/2018/10/relationships/authors", target: "authors.xml"),
        ], parts: [
            Part(name: "ppt/comments/modernComment_100_0.xml", type: "application/vnd.ms-powerpoint.comments+xml", text: """
            <p188:cmLst xmlns:a="\(drawing)" xmlns:r="\(relationships)" xmlns:p188="\(modern)">\
            <p188:cm id="{C1}" authorId="{A1}" created="2026-03-03T10:15:30.123"><p188:replyLst>\
            <p188:reply id="{R1}" authorId="{A2}" created="2026-03-03T11:00:00.000">\(body("Agreed"))</p188:reply></p188:replyLst>\
            \(body("Finance accepts 34000"))</p188:cm></p188:cmLst>
            """),
            Part(name: "ppt/authors.xml", type: "application/vnd.ms-powerpoint.authors+xml", text: """
            <p188:authorLst xmlns:p188="\(modern)"><p188:author id="{A1}" name="Priya Nair" initials="PN" userId="priya" providerId="None"/>\
            <p188:author id="{A2}" name="Marcus Wu" initials="MW" userId="marcus" providerId="None"/></p188:authorLst>
            """),
        ])
    }

    static let changesLink = Link(id: "x1", type: "http://schemas.microsoft.com/office/2016/11/relationships/changesInfo", target: "changesInfos/changesInfo1.xml")

    /// What PowerPoint notes for someone who is signed in: every edit, by whom and when. `person` names them.
    static func edits(by person: String = "name=\"Priya Nair\" userId=\"1a2b3c\" providerId=\"LiveId\"") -> Part {
        func data(_ time: String) -> String { "<pc:chgData \(person) clId=\"{D1}\"\(time)/>" }
        return Part(name: "ppt/changesInfos/changesInfo1.xml", type: "application/vnd.ms-powerpoint.changesinfo+xml", text: """
        <pc:chgInfo xmlns:pc="http://schemas.microsoft.com/office/powerpoint/2013/main/command"><pc:docChgLst>\(data(""))\
        <pc:docChg chg="modSld">\(data(" dt=\"2026-03-03T10:15:30.123\" v=\"3\""))<pc:sldChg chg="modSp">\(data(" dt=\"2026-03-03T10:12:00.000\" v=\"2\""))\
        </pc:sldChg></pc:docChg></pc:docChgLst></pc:chgInfo>
        """)
    }

    static let revisionsLink = Link(id: "x2", type: "http://schemas.microsoft.com/office/2015/10/relationships/revisionInfo", target: "revisionInfo.xml")

    /// How far each session that was open got. It has a number for the session and a time, but nobody's name.
    static let revisions = Part(name: "ppt/revisionInfo.xml", type: "application/vnd.ms-powerpoint.revisioninfo+xml", text: """
    <p1510:revInfo xmlns:p1510="http://schemas.microsoft.com/office/powerpoint/2015/10/main"><p1510:revLst>\
    <p1510:client id="{S1}" v="3" dt="2026-03-03T10:15:30.123"/></p1510:revLst></p1510:revInfo>
    """)

    /// One slide, and the record of who edited it.
    static let edited = deck(links: [changesLink, revisionsLink], parts: [edits(), revisions])

    private static func start(_ main: String) -> Part {
        Part(name: package, type: nil, text: "", links: [Link(id: "main", type: "officeDocument", target: main)])
    }
}
