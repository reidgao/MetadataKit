import Foundation
import Testing
@testable import MetadataKit

/// Accepting tracked changes and removing comments takes their markup out of a Word file and nothing else: every other
/// byte is the one that was there, so nobody's text changes on the way.
@Suite struct WordCleanerTests {
    private static let wordNamespace = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    private static let linkNamespace = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let change = "w:id=\"9\" w:author=\"Private\" w:date=\"2026-01-01T00:00:00Z\""
    private static let tracked = "<w:p><w:ins \(change)><w:r><w:t>Added</w:t></w:r></w:ins></w:p>"
    private static let accepted = "<w:p><w:r><w:t>Added</w:t></w:r></w:p>"

    private static func document(_ body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>\
        <w:document xmlns:w="\(wordNamespace)" xmlns:r="\(linkNamespace)" xmlns:wp="urn:drawing"><w:body>\(body)</w:body></w:document>
        """
    }

    /// One part of a Word file after cleaning the file.
    private static func clean(part: String = "word/document.xml", _ bytes: [UInt8]) throws -> [UInt8] {
        let file = try ZipArchive(bytes: [UInt8](Data(contentsOf: Support.fixture("Tracked.docx"))))
        let cleaned = try ZipArchive(bytes: WordCleaner.clean(file.patched([part: bytes])))
        return try #require(try cleaned.read(part))
    }

    private static func clean(_ body: String) throws -> String {
        try String(decoding: clean([UInt8](document(body).utf8)), as: UTF8.self)
    }

    // MARK: What nobody changed

    @Test(arguments: [" ", "   ", "\t", "\n", " \t ", "\u{A0}", "&#x20;", "&#9;", "<![CDATA[ ]]>"])
    func textOfOnlySpacesStays(space: String) throws {
        let paragraph = "<w:p><w:r><w:t>Alpha</w:t></w:r><w:r><w:t xml:space=\"preserve\">\(space)</w:t></w:r><w:r><w:t>Beta</w:t></w:r></w:p>"
        #expect(try Self.clean(paragraph + Self.tracked) == Self.document(paragraph + Self.accepted))
    }

    @Test(arguments: ["&#10;", "&#xA;", "&#9;", "&#13;", "&#13;&#10;"])
    func attributesKeepTheirLineBreaks(lineBreak: String) throws {
        let paragraph = "<w:p><w:r><w:drawing><wp:docPr id=\"1\" descr=\"First line\(lineBreak)Second line\"/></w:drawing></w:r></w:p>"
        #expect(try Self.clean(paragraph + Self.tracked) == Self.document(paragraph + Self.accepted))
    }

    /// Other ways to write the same XML, all of them legal, and tabs, line breaks and empty runs.
    @Test(arguments: [
        "<w:p><w:r><w:t>One</w:t><w:tab/><w:t xml:space=\"preserve\">\ttwo </w:t><w:br/><w:t/></w:r><w:r></w:r></w:p>",
        "<w:p w:rsidR='00A1' ><w:r ><w:t\n>Alpha</w:t ></w:r\t></w:p>",
        "<w:p><w:r><w:t>Tom &amp; Ann&#8217;s &lt;plan&gt; &quot;A&quot; &#x1F600;</w:t></w:r></w:p>",
        "<w:p><!-- <w:ins> --><w:r><w:t>Al<!-- - -->pha</w:t></w:r><?mark <w:del> ?></w:p>",
        "<w:p><w:r><w:t><![CDATA[<w:ins>a > b</w:ins>]]></w:t></w:r></w:p>",
        "<w:p><w:r><w:drawing><wp:docPr id=\"1\" title='\"a\" > b' descr=\"it's /> --> here\"/></w:drawing></w:r></w:p>",
        "<w:p>\r\n  <w:r>\r\n    <w:t>Indented</w:t>\r\n  </w:r>\r\n</w:p>",
        "<p xmlns=\"urn:other\" xmlns:x=\"urn:x\"><x:ins x:id=\"1\"> </x:ins></p>",
    ])
    func paragraphsWithoutChangesStayByteForByte(paragraph: String) throws {
        #expect(try Self.clean(Self.tracked + paragraph + Self.tracked) == Self.document(Self.accepted + paragraph + Self.accepted))
    }

    // MARK: What was changed

    @Test func acceptedTextKeepsEverySpace() throws {
        let body = """
            <w:p><w:r><w:t xml:space="preserve">Pay </w:t></w:r>\
            <w:del \(Self.change)><w:r><w:delText xml:space="preserve"> 1,000 </w:delText></w:r></w:del>\
            <w:ins \(Self.change)><w:r><w:t>10,000</w:t></w:r><w:r><w:t xml:space="preserve"> </w:t></w:r></w:ins>\
            <w:commentRangeStart w:id="0"/><w:r><w:t>U</w:t></w:r><w:commentRangeEnd w:id="0"/>\
            <w:r><w:t>SD</w:t><w:commentReference w:id="0"/><w:tab/></w:r>\
            <w:moveFrom \(Self.change)><w:r><w:t>gone</w:t></w:r></w:moveFrom>\
            <w:moveTo \(Self.change)><w:r><w:t xml:space="preserve">\t</w:t></w:r></w:moveTo></w:p>
            """
        let expected = """
            <w:p><w:r><w:t xml:space="preserve">Pay </w:t></w:r>\
            <w:r><w:t>10,000</w:t></w:r><w:r><w:t xml:space="preserve"> </w:t></w:r>\
            <w:r><w:t>U</w:t></w:r>\
            <w:r><w:t>SD</w:t><w:tab/></w:r>\
            <w:r><w:t xml:space="preserve">\t</w:t></w:r></w:p>
            """
        #expect(try Self.clean(body) == Self.document(expected))
    }

    /// An insertion can hold another one, a deletion, a formatting change, or nothing at all.
    @Test func changesInsideChangesAreAccepted() throws {
        let body = """
            <w:p><w:pPr><w:rPr><w:ins \(Self.change)/><w:b/></w:rPr><w:pPrChange \(Self.change)><w:pPr/></w:pPrChange></w:pPr>\
            <w:ins \(Self.change)><w:ins \(Self.change)><w:r><w:rPr><w:i/><w:rPrChange \(Self.change)><w:rPr><w:del \(Self.change)/></w:rPr>\
            </w:rPrChange></w:rPr><w:t>Both</w:t></w:r></w:ins>\
            <w:del \(Self.change)><w:r><w:delText>never seen</w:delText></w:r></w:del></w:ins><w:ins \(Self.change)></w:ins></w:p>
            """
        let expected = "<w:p><w:pPr><w:rPr><w:b/></w:rPr></w:pPr><w:r><w:rPr><w:i/></w:rPr><w:t>Both</w:t></w:r></w:p>"
        #expect(try Self.clean(body) == Self.document(expected))
    }

    /// The tags that go can be written in other ways too, and a name can hold what usually ends a tag.
    @Test(arguments: [
        "<w:ins w:author='> \"Ann\" /'\n  w:id=\"1\"\n>|</w:ins\n>",
        "<w:moveTo w:author=\"Tom's /> &lt;/w:moveTo>\" >|</w:moveTo\t>",
        "<x:ins xmlns:x=\"\(wordNamespace)\" x:author=\"Ann\">|</x:ins>",
        "<w:del w:author='/>'><!-- </w:del> --><w:r><![CDATA[</w:del>]]></w:r></w:del>|<w:del w:id=\"1\"></w:del>",
    ])
    func tagsAreFoundHoweverTheyAreWritten(change: String) throws {
        let run = "<w:r><w:t xml:space=\"preserve\"> Added </w:t></w:r>"
        #expect(try Self.clean("<w:p>\(change.replacingOccurrences(of: "|", with: run))</w:p>") == Self.document("<w:p>\(run)</w:p>"))
    }

    /// Many arrangements of runs, some of them only a space, with and without changes and comments around them.
    @Test(arguments: 0..<40 as Range<UInt64>)
    func anyMixOfChangesLeavesTheAcceptedRuns(seed: UInt64) throws {
        var random = SeededGenerator(seed: seed)
        var before = "", after = ""
        for id in 0..<60 {
            let text = [" ", "\t", "\u{A0}", "word", " word", "word ", "a&#10;b", ""].randomElement(using: &random) ?? ""
            let run = "<w:r><w:rPr><w:b/></w:rPr><w:t xml:space=\"preserve\">\(text)</w:t></w:r>"
            let mark = "w:id=\"\(id)\" w:author=\"Private\""
            switch Int.random(in: 0..<7, using: &random) {
            case 0: before += "<w:ins \(mark)>\(run)</w:ins>"; after += run
            case 1: before += "<w:moveTo \(mark)>\(run)\(run)</w:moveTo>"; after += run + run
            case 2: before += "<w:del \(mark)>\(run)</w:del>"
            case 3: before += "<w:moveFrom \(mark)>\(run)</w:moveFrom>"
            case 4: before += "<w:commentRangeStart w:id=\"\(id)\"/>\(run)<w:commentRangeEnd w:id=\"\(id)\"/>"; after += run
            case 5: before += "</w:p><w:p>"; after += "</w:p><w:p>"
            default: before += run; after += run
            }
        }
        let start = "<w:p><w:del w:id=\"99\"/>"
        #expect(try Self.clean("\(start)\(before)</w:p>") == Self.document("<w:p>\(after)</w:p>"))
    }

    // MARK: Around the text

    /// Word puts a line break after the header; others write a byte order mark, comments, or a line break at the end.
    @Test func whatSurroundsTheDocumentStays() throws {
        func part(_ paragraphs: String) -> [UInt8] {
            let document = Self.document(paragraphs).replacingOccurrences(of: "?><", with: "?>\r\n<!-- <w:ins> --><?mark?>\n<")
            return [UInt8]("\u{FEFF}\(document)\n<!-- end -->\n".utf8)
        }
        #expect(try Self.clean(part(Self.tracked)) == part(Self.accepted))
    }

    /// Both byte orders, with and without the mark that tells them apart. The header says UTF-16, so it has to stay UTF-16.
    @Test(arguments: [String.Encoding.utf16LittleEndian, .utf16BigEndian], ["\u{FEFF}", ""])
    func otherEncodingsStay(encoding: String.Encoding, mark: String) throws {
        func header(_ paragraphs: String) throws -> [UInt8] {
            let xml = "\(mark)<?xml version=\"1.0\" encoding=\"UTF-16\"?><w:hdr xmlns:w=\"\(Self.wordNamespace)\">\(paragraphs)</w:hdr>"
            return try [UInt8](#require(xml.data(using: encoding)))
        }
        let paragraph = "<w:p><w:r><w:t xml:space=\"preserve\"> </w:t></w:r><w:r><w:t>Größe 😀 第一</w:t></w:r></w:p>"
        #expect(try Self.clean(part: "word/header1.xml", header(paragraph + Self.tracked)) == header(paragraph + Self.accepted))
    }

    @Test func linksAndListingsLoseOnlyTheComments() throws {
        let file = try ZipArchive(bytes: [UInt8](Data(contentsOf: Support.fixture("Tracked.docx"))))
        let cleaned = try ZipArchive(bytes: WordCleaner.clean(file.bytes))
        for (part, element) in [("word/_rels/document.xml.rels", "<Relationship "), ("[Content_Types].xml", "<Override ")] {
            let lines = try String(decoding: #require(try file.read(part)), as: UTF8.self).components(separatedBy: "\n")
            let expected = lines.map { $0.hasPrefix(element) && $0.contains("comments.xml") ? "" : $0 }.joined(separator: "\n")
            #expect(try String(decoding: #require(try cleaned.read(part)), as: UTF8.self) == expected)
        }
    }

    @Test func savingKeepsTheTextAndReportsNoHistory() async throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let paragraph = """
            <w:p><w:r><w:t>Alpha</w:t></w:r><w:r><w:t xml:space="preserve"> </w:t></w:r><w:r><w:t>Beta</w:t></w:r>\
            <w:r><w:drawing><wp:docPr id="1" descr="First line&#10;Second line"/></w:drawing></w:r></w:p>
            """
        let file = try ZipArchive(bytes: [UInt8](Data(contentsOf: url)))
        try Data(file.patched(["word/document.xml": [UInt8](Self.document(paragraph + Self.tracked).utf8)])).write(to: url)
        try await MetadataFile.save(url, Changes(removeHistory: true), exiftool: Support.exiftool)
        let saved = try #require(try ZipArchive(bytes: [UInt8](Data(contentsOf: url))).read("word/document.xml"))
        #expect(String(decoding: saved, as: UTF8.self) == Self.document(paragraph + Self.accepted))
        #expect(ChangeHistory.read(url)?.hasRecordedChanges == false)
    }

    // MARK: Files in comments

    private static let commentsPart: Set<String> = ["word/comments.xml"]
    private static let comments = commentsPart.union(["word/_rels/comments.xml.rels"])

    private static func link(_ target: String, kind: String = "image", external: Bool = false, id: String? = nil) -> String {
        let type = kind.contains("/") ? kind : "\(linkNamespace)/\(kind)"
        let mode = external ? " TargetMode=\"External\"" : ""
        return "\(id.map { "Id=\"\($0)\" " } ?? "")Type=\"\(type)\" Target=\"\(target)\"\(mode)"
    }

    /// Puts more files and links in a Word file, and says which files cleaning takes out of it. Everything else has to
    /// stay byte for byte, except `texts`, and the lines that name what went or are one of the `unused` links.
    private static func removed(
        files: [String], links: [String: [String]] = [:], texts: [String: String] = [:], unused: [String] = [],
        by rewriting: ([UInt8]) throws -> [UInt8] = WordCleaner.clean
    ) throws -> Set<String> {
        func text(_ part: String, in file: ZipArchive) throws -> String { try String(decoding: file.read(part) ?? [], as: UTF8.self) }
        func listing(_ name: String) -> String {
            let plain = name.removingPercentEncoding ?? name
            return "PartName=\"/\(plain.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? plain)\""
        }
        let word = try ZipArchive(bytes: [UInt8](Data(contentsOf: Support.fixture("Tracked.docx"))))
        var parts = Dictionary(uniqueKeysWithValues: files.map { ($0, "<file>\($0)</file>") }).merging(texts) { $1 }
        for (name, links) in links {
            let added = links.enumerated().map { "<Relationship \($1.hasPrefix("Id=") ? "" : "Id=\"more\($0)\" ")\($1)/>\n" }.joined()
            let old = word.entry(named: name) == nil
                ? "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">\n</Relationships>" : try text(name, in: word)
            parts[name] = old.replacingOccurrences(of: "</Relationships>", with: "\(added)</Relationships>")
        }
        let types = files.map { "<Override \(listing($0)) ContentType=\"application/octet-stream\"/>\n" }.joined()
        parts["[Content_Types].xml"] = try text("[Content_Types].xml", in: word).replacingOccurrences(of: "</Types>", with: "\(types)</Types>")

        let file = try ZipArchive(bytes: word.patched(parts.mapValues { [UInt8]($0.utf8) }))
        let cleaned = try ZipArchive(bytes: rewriting(file.bytes))
        let left = Set(cleaned.entries.map(\.name))
        let removed = Set(file.entries.map(\.name)).subtracting(left)
        let mentions = removed.map(listing) + ["Target=\"comments.xml\""] + unused.map { "Id=\"\($0)\"" }
        for name in left where name != "word/document.xml" && texts[name] == nil {
            let lines = try text(name, in: file).components(separatedBy: "\n")
            let expected = lines.map { mentions.contains(where: $0.contains) ? "" : $0 }.joined(separator: "\n")
            #expect(try text(name, in: cleaned) == expected, "\(name)")
        }
        return removed
    }

    /// A picture in a comment is a file of its own. A chart is several that lead to each other, and one of them is the
    /// workbook with its numbers.
    @Test func filesOnlyCommentsUseGoWithThem() throws {
        let files = ["word/media/comment9.png", "word/charts/chart1.xml", "word/charts/style1.xml", "word/embeddings/book.xlsx"]
        let removed = try Self.removed(files: files, links: [
            "word/_rels/comments.xml.rels": [Self.link("media/comment9.png"), Self.link("charts/chart1.xml", kind: "chart")],
            "word/charts/_rels/chart1.xml.rels": [Self.link("style1.xml"), Self.link("../embeddings/book.xlsx", kind: "package")],
            "word/charts/_rels/style1.xml.rels": [Self.link("chart1.xml")],
        ])
        let theirLinks = ["word/charts/_rels/chart1.xml.rels", "word/charts/_rels/style1.xml.rels"]
        #expect(removed == Self.comments.union(files).union(theirLinks))
    }

    /// Word stores a picture once, however many places show it.
    @Test(arguments: ["document", "header1", "footer1", "footnotes", "endnotes"])
    func filesUsedOutsideCommentsStay(part: String) throws {
        let parts = ["header1", "footer1", "footnotes", "endnotes"]
        var links = [
            "word/_rels/comments.xml.rels": [Self.link("media/logo.png")],
            "word/_rels/document.xml.rels": parts.map { Self.link("\($0).xml", kind: $0.filter(\.isLetter)) },
        ]
        links["word/_rels/\(part).xml.rels", default: []].append(Self.link("media/logo.png"))
        #expect(try Self.removed(files: ["word/media/logo.png"] + parts.map { "word/\($0).xml" }, links: links) == Self.comments)
    }

    /// A chart in a comment goes, but not the workbook that a chart in the text uses too, whether or not the document
    /// still leads to that chart.
    @Test(arguments: [["charts/chart2.xml"], []])
    func filesSharedWithAnotherFileStay(inText: [String]) throws {
        let workbook = Self.link("../embeddings/book.xlsx", kind: "package")
        let files = ["word/charts/chart1.xml", "word/charts/chart2.xml", "word/embeddings/book.xlsx"]
        let removed = try Self.removed(files: files, links: [
            "word/_rels/comments.xml.rels": [Self.link("charts/chart1.xml", kind: "chart")],
            "word/_rels/document.xml.rels": inText.map { Self.link($0, kind: "chart") },
            "word/charts/_rels/chart1.xml.rels": [workbook],
            "word/charts/_rels/chart2.xml.rels": [workbook],
        ])
        #expect(removed == Self.comments.union(["word/charts/chart1.xml", "word/charts/_rels/chart1.xml.rels"]))
    }

    /// A link out of the file says nothing about a file inside with the same name.
    @Test func linksOutOfTheFileAreNotFiles() throws {
        let removed = try Self.removed(files: ["word/media/comment9.png", "word/media/other.png"], links: [
            "word/_rels/comments.xml.rels": [Self.link("media/comment9.png"), Self.link("media/other.png", external: true)],
            "word/_rels/document.xml.rels": [Self.link("media/comment9.png", external: true)],
        ])
        #expect(removed == Self.comments.union(["word/media/comment9.png"]))
    }

    /// Names are the same in upper and lower case, and can have escapes or start from the top of the file.
    @Test(arguments: ["word/media/Plan A 50%.png", "word/media/Plan%20A%2050%25.png"],
          ["media/Plan A 50%.png", "media/plan%20a%2050%25.PNG", "/word/media/Plan%20A%2050%25.png", "../word/./media/Plan A 50%.png"])
    func filesAreFoundHoweverTheLinkIsWritten(file: String, target: String) throws {
        let link = ["word/_rels/comments.xml.rels": [Self.link(target)]]
        #expect(try Self.removed(files: [file], links: link) == Self.comments.union([file]))
        for other in ["media/Plan%20A%2050%25.png", "media/PLAN A 50%.png"] {
            let both = link.merging(["word/_rels/document.xml.rels": [Self.link(other)]]) { $1 }
            #expect(try Self.removed(files: [file], links: both) == Self.comments)
        }
    }

    /// A link that is damaged, or in a file whose name is in upper case, still shows that the document uses the picture.
    @Test(arguments: [("word/_rels/document.xml.rels", "Target=\"media/logo.png\""), ("word/_rels/header1.xml.RELS", link("media/logo.png"))])
    func filesWithUnusualLinksStay(name: String, other: String) throws {
        let links = ["word/_rels/comments.xml.rels": [Self.link("media/logo.png")], name: [other]]
        #expect(try Self.removed(files: ["word/media/logo.png", "word/header1.xml"], links: links) == Self.comments)
    }

    /// Links from a comment can lead anywhere, also to what the document can't do without and to nothing at all.
    @Test func commentsTakeNothingTheDocumentNeeds() throws {
        let targets = ["document.xml", "styles.xml", "comments.xml", "_rels/document.xml.rels", "../_rels/.rels", "../[Content_Types].xml",
                       "../docProps/core.xml", "/", "media/missing.png", "NULL", "#top", ""]
        let removed = try Self.removed(files: ["word/styles.xml"], links: [
            "word/_rels/comments.xml.rels": targets.map { Self.link($0) },
            "word/_rels/document.xml.rels": [Self.link("styles.xml", kind: "styles")],
        ])
        #expect(removed == Self.comments)
    }

    /// The document also stays when `_rels/.rels` is damaged and only a comment leads to it.
    @Test func theDocumentStaysWithoutALinkToIt() throws {
        let links = ["word/_rels/comments.xml.rels": [Self.link("document.xml")]]
        #expect(try Self.removed(files: ["_rels/.rels"], links: links) == Self.comments)
    }

    // MARK: Files in deleted text

    private static func picture(_ link: String) -> String {
        "<w:r><w:drawing><wp:inline><a:blip xmlns:a=\"urn:picture\" r:embed=\"\(link)\"/></wp:inline></w:drawing></w:r>"
    }

    private static func deleted(_ content: String) -> String { "<w:p><w:del \(change)>\(content)</w:del></w:p>" }

    /// A picture can also link to the original on someone's computer. Links that nothing named before stay.
    @Test(arguments: ["document", "header1", "footer1", "footnotes", "endnotes"])
    func filesOnlyDeletedTextUsesGoWithIt(part: String) throws {
        let parts = ["header1", "footer1", "footnotes", "endnotes"]
        var links = [
            "word/_rels/document.xml.rels": parts.map { Self.link("\($0).xml", kind: $0.filter(\.isLetter)) },
            "word/charts/_rels/chart1.xml.rels": [Self.link("../embeddings/book.xlsx", kind: "package")],
        ]
        links["word/_rels/\(part).xml.rels", default: []] += [
            Self.link("media/old.png", id: "old"), Self.link("file:///C:/Users/jane/old.png", external: true, id: "original"),
            Self.link("charts/chart1.xml", kind: "chart", id: "chart"), Self.link("media/new.png", id: "new"), Self.link("media/other.png"),
        ]
        let blip = "<w:r><w:drawing><a:blip xmlns:a=\"urn:picture\" r:embed=\"old\" r:link=\"original\"/></w:drawing></w:r>"
        let chart = "<w:r><w:drawing><c:chart xmlns:c=\"urn:chart\" r:id=\"chart\"/></w:drawing></w:r>"
        let removed = try Self.removed(
            files: parts.map { "word/\($0).xml" } + ["word/media/old.png", "word/media/new.png", "word/media/other.png",
                                                     "word/charts/chart1.xml", "word/embeddings/book.xlsx"],
            links: links, texts: ["word/\(part).xml": Self.document(Self.deleted(blip + chart) + "<w:p>\(Self.picture("new"))</w:p>")],
            unused: ["old", "original", "chart"]
        )
        #expect(removed == Self.commentsPart.union(["word/media/old.png", "word/charts/chart1.xml", "word/charts/_rels/chart1.xml.rels",
                                                "word/embeddings/book.xlsx"]))
    }

    /// Older drawings and other programs name links in their own ways.
    @Test(arguments: [
        "<v:imagedata xmlns:v=\"urn:schemas-microsoft-com:vml\" r:id=\"old\"/>",
        "<v:fill xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:o=\"urn:schemas-microsoft-com:office:office\" o:relid=\"old\"/>",
        "<blip xmlns=\"urn:picture\" xmlns:s='http://purl.oclc.org/ooxml/officeDocument/relationships' s:embed='old'/>",
    ])
    func linksAreFoundHoweverTheTextNamesThem(name: String) throws {
        let removed = try Self.removed(
            files: ["word/media/old.png"], links: ["word/_rels/document.xml.rels": [Self.link("media/old.png", id: "old")]],
            texts: ["word/document.xml": Self.document(Self.deleted("<w:r><w:pict>\(name)</w:pict></w:r>"))], unused: ["old"]
        )
        #expect(removed == Self.commentsPart.union(["word/media/old.png"]))
    }

    /// Word stores a picture once, so the text that stays may show the one that was deleted or moved.
    @Test(arguments: [
        (deleted(picture("logo")) + "<w:p>\(picture("logo"))</w:p>", []),
        ("<w:p><w:moveFrom \(change)>\(picture("logo"))</w:moveFrom></w:p><w:p><w:moveTo \(change)>\(picture("logo"))</w:moveTo></w:p>", []),
        ("<w:p><w:ins \(change)>\(picture("logo"))<w:del \(change)>\(picture("logo"))</w:del></w:ins></w:p>", []),
        (deleted(picture("logo")) + "<w:p>\(picture("same"))</w:p>", ["logo"]),
        (deleted(picture("logo") + picture("same")), ["logo", "same"]),
    ])
    func filesUsedOutsideDeletedTextStay(body: String, unused: [String]) throws {
        let removed = try Self.removed(
            files: ["word/media/logo.png", "word/header1.xml"],
            links: [
                "word/_rels/document.xml.rels": ["logo", "same"].map { Self.link("media/logo.png", id: $0) },
                "word/_rels/header1.xml.rels": [Self.link("media/logo.png")],
            ],
            texts: ["word/document.xml": Self.document(body)], unused: unused
        )
        #expect(removed == Self.commentsPart)
    }

    /// The data of a diagram names its drawing, which repeats all the text, by a link of the document. The document itself
    /// never mentions it.
    @Test func diagramsGoWithTheirDrawing() throws {
        func data(drawing: String) -> String {
            "<d:dataModel xmlns:d=\"urn:diagram\"><x:dataModelExt xmlns:x=\"http://schemas.microsoft.com/office/drawing/2008/diagram\""
                + " relId=\"\(drawing)\"/></d:dataModel>"
        }
        func diagram(_ number: Int) -> String {
            "<w:r><w:drawing><d:relIds xmlns:d=\"urn:diagram\" r:dm=\"data\(number)\" r:lo=\"layout\(number)\"/></w:drawing></w:r>"
        }
        let removed = try Self.removed(
            files: [1, 2].flatMap { number in ["data", "layout", "drawing"].map { "word/diagrams/\($0)\(number).xml" } } + ["word/media/old.png"],
            links: [
                "word/_rels/document.xml.rels": [1, 2].flatMap { number in [
                    Self.link("diagrams/data\(number).xml", kind: "diagramData", id: "data\(number)"),
                    Self.link("diagrams/layout\(number).xml", kind: "diagramLayout", id: "layout\(number)"),
                    Self.link("diagrams/drawing\(number).xml", kind: "http://schemas.microsoft.com/office/2007/relationships/diagramDrawing",
                              id: "drawing\(number)"),
                ] },
                "word/diagrams/_rels/drawing1.xml.rels": [Self.link("../media/old.png")],
            ],
            texts: [
                "word/document.xml": Self.document(Self.deleted(diagram(1)) + "<w:p>\(diagram(2))</w:p>"),
                "word/diagrams/data1.xml": data(drawing: "drawing1"), "word/diagrams/data2.xml": data(drawing: "drawing2"),
            ],
            unused: ["data1", "layout1", "drawing1"]
        )
        #expect(removed == Self.commentsPart.union(["data1", "layout1", "drawing1"].map { "word/diagrams/\($0).xml" })
            .union(["word/diagrams/_rels/drawing1.xml.rels", "word/media/old.png"]))
    }

    /// A document needs its styles and the like without ever naming the links to them. Text copied from another file can
    /// bring along a name that means one of them here.
    @Test(arguments: ["styles", "numbering", "settings", "webSettings", "fontTable", "theme", "header", "footer", "footnotes", "endnotes",
                      "glossaryDocument"])
    func deletedTextTakesNothingTheDocumentNeeds(kind: String) throws {
        let removed = try Self.removed(
            files: ["word/\(kind).xml"], links: ["word/_rels/document.xml.rels": [Self.link("\(kind).xml", kind: kind, id: "needed")]],
            texts: ["word/document.xml": Self.document(Self.deleted(Self.picture("needed")))]
        )
        #expect(removed == Self.commentsPart)
    }

    // MARK: Tasks

    /// Word keeps the tasks assigned in comments, with everyone's name and address, in a part of its own.
    private static let tasks = """
        <t:Tasks xmlns:t="http://schemas.microsoft.com/office/tasks/2019/documenttasks"><t:Task id="{1}"><t:Anchor><t:Comment id="0"/></t:Anchor>\
        <t:History><t:Event time="2026-01-01T00:00:00Z" id="{2}"><t:Assign userId="S::jane@example.com::1" userProvider="AD" userName="Jane Roe"/>\
        </t:Event></t:History></t:Task></t:Tasks>
        """
    private static let tasksKind = "http://schemas.microsoft.com/office/2019/05/relationships/documenttasks"

    @Test(arguments: [("word/documenttasks/documenttasks1.xml", true), ("word/documenttasks/documenttasks1.xml", false), ("word/other.xml", true)])
    func tasksGoWithTheComments(part: String, isLinked: Bool) throws {
        let link = Self.link("/\(part)", kind: Self.tasksKind, id: "tasks")
        let removed = try Self.removed(files: [part], links: isLinked ? ["word/_rels/document.xml.rels": [link]] : [:],
                                       texts: [part: Self.tasks], unused: ["tasks"])
        #expect(removed == Self.commentsPart.union([part]))
    }

    /// They can outlive the comments they were assigned in.
    @Test func tasksAloneAreReportedAndRemoved() async throws {
        let url = try Support.copy("OOXML.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let file = try ZipArchive(bytes: [UInt8](Data(contentsOf: url)))
        let part = "word/documenttasks/documenttasks1.xml"
        try Data(file.patched([part: [UInt8](Self.tasks.utf8)])).write(to: url)
        #expect(HistoryCleaner.hasRemovableHistory(url))
        #expect(ChangeHistory.read(url)?.hasRecordedChanges == true)
        try await MetadataFile.save(url, Changes(removeHistory: true), exiftool: Support.exiftool)
        #expect(try ZipArchive(bytes: [UInt8](Data(contentsOf: url))).entry(named: part) == nil)
        #expect(ChangeHistory.read(url)?.hasRecordedChanges == false)
    }

    /// Another program can take a part out and leave the link to it. Then only the link is left to remove.
    @Test(arguments: [tasksKind, "http://schemas.microsoft.com/office/2016/09/relationships/commentsIds"])
    func linksToMissingCommentPartsGo(kind: String) throws {
        let links = ["word/_rels/document.xml.rels": [Self.link("missing.xml", kind: kind, id: "missing")]]
        #expect(try Self.removed(files: [], links: links, unused: ["missing"]) == Self.commentsPart)
    }

    /// Names are the same in upper and lower case, so this link leads to the document itself.
    @Test(arguments: ["Document.xml", "document.xml"])
    func aDocumentLinkedAsACommentPartIsRefused(target: String) {
        let links = ["word/_rels/document.xml.rels": [Self.link(target, kind: Self.tasksKind)]]
        #expect(throws: MetadataError.self) { try Self.removed(files: [], links: links) }
    }

    // MARK: Old versions

    /// Going back to an old version rejects the changes instead, but the comments and all that belongs to them go too.
    @Test func oldVersionsKeepNothingOfTheComments() throws {
        let tasks = "word/documenttasks/documenttasks1.xml"
        let removed = try Self.removed(
            files: ["word/media/comment.png", "word/media/logo.png", "word/notes.xml", tasks],
            links: [
                "word/_rels/comments.xml.rels": [Self.link("media/comment.png"), Self.link("media/logo.png")],
                "word/_rels/document.xml.rels": [
                    Self.link("media/logo.png"), Self.link("notes.xml", kind: "http://schemas.microsoft.com/office/2011/relationships/commentsExtended", id: "notes"),
                    Self.link("documenttasks/documenttasks1.xml", kind: Self.tasksKind, id: "tasks"),
                ],
            ],
            texts: ["word/notes.xml": "<x:commentsEx xmlns:x=\"urn:x\"/>", tasks: Self.tasks], unused: ["notes", "tasks"]
        ) { try WordReconstructor.reconstruct($0, cutoff: nil, acceptAll: false) }
        #expect(removed == Self.comments.union(["word/media/comment.png", "word/notes.xml", tasks]))
    }

    /// One picture was added in January and another deleted in March.
    @Test(arguments: [("2025-12-01", ["new"]), ("2026-02-01", []), ("2026-04-01", ["old"])])
    func oldVersionsHaveOnlyThePicturesOfTheirTime(day: String, unused: [String]) throws {
        let body = """
            <w:p><w:ins w:id="1" w:date="2026-01-01T00:00:00Z">\(Self.picture("new"))</w:ins>\
            <w:del w:id="2" w:date="2026-03-01T00:00:00Z">\(Self.picture("old"))</w:del></w:p>
            """
        let cutoff = try #require(WordHistory.date("\(day)T00:00:00Z"))
        let removed = try Self.removed(
            files: ["word/media/new.png", "word/media/old.png"],
            links: ["word/_rels/document.xml.rels": [Self.link("media/new.png", id: "new"), Self.link("media/old.png", id: "old")]],
            texts: ["word/document.xml": Self.document(body)], unused: unused
        ) { try WordReconstructor.reconstruct($0, cutoff: cutoff, acceptAll: false) }
        #expect(removed == Self.commentsPart.union(unused.map { "word/media/\($0).png" }))
    }

    // MARK: Files left alone

    /// What is inside a tracked insertion may lean on a namespace or on spacing that only the insertion's tag declares.
    /// Taking the tag away would turn the text into something Word can't read, or trim it.
    @Test(arguments: [
        "<ins xmlns=\"\(wordNamespace)\"><r><t>New</t></r></ins>",
        "<w:ins \(change) xmlns:q=\"urn:q\"><w:r><q:x/><w:t>New</w:t></w:r></w:ins>",
        "<w:ins \(change) xmlns:q=\"urn:q\"><w:r q:y=\"1\"><w:t>New</w:t></w:r></w:ins>",
        "<w:ins \(change) xmlns:q=\"urn:q\"><w:r><w:t choice=\"q\">New</w:t></w:r></w:ins>",
        "<w:ins \(change) xmlns:wp=\"urn:another\"><w:r><wp:x/><w:t>New</w:t></w:r></w:ins>",
        "<w:ins \(change) xml:space=\"preserve\"><w:r><w:t> New </w:t></w:r></w:ins>",
    ])
    func insertionsTheirTextDependsOnAreRefused(insertion: String) throws {
        #expect(throws: MetadataError.historyWouldChangeContent) { try Self.clean("<w:p>\(insertion)</w:p>") }
    }

    /// A namespace only the insertion itself used, or one that is declared around it as well, isn't missed.
    @Test(arguments: [
        "xmlns:w16du=\"urn:date\" w16du:dateUtc=\"2026-01-01T00:00:00Z\"",
        "xmlns:w=\"\(wordNamespace)\"",
    ])
    func insertionsWithDeclarationsNobodyNeedsAreAccepted(declaration: String) throws {
        let insertion = "<w:p><w:ins \(Self.change) \(declaration)><w:r><w:t>Added</w:t></w:r></w:ins></w:p>"
        #expect(try Self.clean(insertion) == Self.document(Self.accepted))
    }

    @Test(arguments: [
        "<w:tbl><w:tr><w:trPr><w:del \(change)/></w:trPr></w:tr></w:tbl>",
        "<w:p><w:pPr><w:rPr><w:del \(change)/></w:rPr></w:pPr></w:p>",
        "<w:tbl><w:tr><w:tc><w:tcPr><w:cellDel \(change)/></w:tcPr></w:tc></w:tr></w:tbl>",
        "<w:tbl><w:tr><w:tc><w:tcPr><w:cellMerge \(change) w:vMerge=\"cont\"/></w:tcPr></w:tc></w:tr></w:tbl>",
    ])
    func deletedRowsCellsAndParagraphMarksAreRefused(body: String) throws {
        #expect(throws: MetadataError.unsupportedStructure(detail: "Structural Word revision")) { try Self.clean(body) }
    }

    /// Elements inside each other without end would crash the app or fill its memory. No real document comes near the limit.
    @Test func onlyExtremeNestingIsRefused() throws {
        func nested(_ levels: Int, _ text: String) -> String {
            (0..<levels).map { "<w:sdt xmlns:p\($0)=\"urn:p\($0)\">" }.joined() + text + String(repeating: "</w:sdt>", count: levels)
        }
        #expect(try Self.clean(nested(200, Self.tracked)) == Self.document(nested(200, Self.accepted)))
        for levels in [300, 20_000] {
            #expect(throws: MetadataError.tooLarge(detail: "XML nesting")) { try Self.clean(nested(levels, Self.tracked)) }
        }
    }

    @Test(arguments: [
        "<!DOCTYPE w:document><w:document xmlns:w=\"\(wordNamespace)\"/>",
        "<!DOCTYPE w:document [<!ENTITY e \"text\">]><w:document xmlns:w=\"\(wordNamespace)\">&e;</w:document>",
        "<w:document xmlns:w=\"\(wordNamespace)\"><w:body></w:document>",
        "<w:document xmlns:w=\"\(wordNamespace)\"/><w:document xmlns:w=\"\(wordNamespace)\"/>",
        "<w:document><w:body/></w:document>",
        "",
    ])
    func damagedDocumentsAreRefused(xml: String) throws {
        #expect(throws: MetadataError.self) { try Self.clean([UInt8](xml.utf8)) }
    }
}

/// The same numbers on every run, so that a failure can be repeated.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {  // SplitMix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
