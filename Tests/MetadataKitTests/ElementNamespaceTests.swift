import Foundation
import Testing
@testable import MetadataKit

/// Office declares the namespaces of its property parts on the root. lxml, and so openpyxl, declares them on the
/// elements that use them, and other writers pick prefixes of their own. A property that can be read in such a file
/// has to be found when it is edited or deleted too.
@Suite struct ElementNamespaceTests {
    private static let cp = "http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
    private static let dc = "http://purl.org/dc/elements/1.1/"
    private static let terms = "http://purl.org/dc/terms/"
    private static let xsi = "http://www.w3.org/2001/XMLSchema-instance"
    private static let custom = "http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"
    private static let vt = "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"
    private static let onRoot = "xmlns:cp=\"\(cp)\" xmlns:dc=\"\(dc)\" xmlns:dcterms=\"\(terms)\" xmlns:xsi=\"\(xsi)\""

    /// One way to write `core.xml`: what stands in the start tag of the root and of each property.
    struct Style: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let root: String
        let properties: KeyValuePairs<String, String>

        init(_ name: String, root: String, author: String, editor: String, date: (String) -> String) {
            testDescription = name
            self.root = root
            properties = ["Author": author, "LastModifiedBy": editor, "CreateDate": date("created"), "ModifyDate": date("modified")]
        }

        func core(_ values: [String: String]) -> String {
            element(root, properties.compactMap { name, tag in values[name].map { element(tag, $0) } }.joined())
        }
    }

    private static let styles = [
        Style("Office", root: "cp:coreProperties \(onRoot)", author: "dc:creator", editor: "cp:lastModifiedBy",
              date: { "dcterms:\($0) xsi:type=\"dcterms:W3CDTF\"" }),
        Style("openpyxl", root: "cp:coreProperties xmlns:cp=\"\(cp)\"", author: "dc:creator xmlns:dc=\"\(dc)\"", editor: "cp:lastModifiedBy",
              date: { "dcterms:\($0) xmlns:dcterms=\"\(terms)\" xmlns:xsi=\"\(xsi)\" xsi:type=\"dcterms:W3CDTF\"" }),
        Style("no prefixes", root: "coreProperties xmlns=\"\(cp)\"", author: "creator xmlns=\"\(dc)\"", editor: "lastModifiedBy",
              date: { "\($0) xmlns=\"\(terms)\" xmlns:t=\"\(terms)\" xmlns:xsi=\"\(xsi)\" xsi:type=\"t:W3CDTF\"" }),
        Style("own prefixes", root: "cp:coreProperties \(onRoot)", author: "a:creator xmlns:a='\(dc)'", editor: "b:lastModifiedBy\n xmlns:b = '\(cp)'",
              date: { "c:\($0) xmlns:c='\(terms)' xmlns:i='\(xsi)' i:type='c:W3CDTF'" }),
    ]
    private static let properties = ["Author", "LastModifiedBy", "CreateDate", "ModifyDate"]
    private static let stored = [
        "Author": "Avery Example", "LastModifiedBy": "Blake Sample", "CreateDate": "2024-03-05T09:30:15Z", "ModifyDate": "2024-03-06T10:45:30Z",
    ]
    private static let edited = [
        "Author": "Casey Demo", "LastModifiedBy": "Casey Demo", "CreateDate": "2020-05-06T07:08:09Z", "ModifyDate": "2020-05-06T07:08:09Z",
    ]

    // MARK: core.xml

    @Test(arguments: styles) func everyStyleReadsTheSame(style: Style) throws {
        #expect(try shown(in: document("core", style.core(Self.stored))) == Self.stored.mapValues(asShown))
    }

    @Test(arguments: styles, properties) func anEditChangesOnlyTheValue(style: Style, property: String) throws {
        let values = Self.stored.merging(Self.edited.filter { $0.key == property }) { $1 }
        let out = try write(document("core", style.core(Self.stored)), property, Self.edited[property])
        #expect(try part("core", of: out) == style.core(values))
        #expect(try shown(in: out) == values.mapValues(asShown))
    }

    @Test(arguments: styles, properties) func aDeletionTakesOutOnlyTheElement(style: Style, property: String) throws {
        let values = Self.stored.filter { $0.key != property }
        let out = try write(document("core", style.core(Self.stored)), property, nil)
        #expect(try part("core", of: out) == style.core(values))
        #expect(try shown(in: out) == values.mapValues(asShown))
    }

    @Test(arguments: styles, properties) func aPropertyThatIsNotThereYetIsAdded(style: Style, property: String) throws {
        let others = Self.stored.filter { $0.key != property }
        let out = try write(document("core", style.core(others)), property, Self.stored[property])
        #expect(try shown(in: out) == Self.stored.mapValues(asShown))
    }

    // MARK: custom.xml

    @Test(arguments: [
        ("Properties xmlns=\"\(custom)\" xmlns:vt=\"\(vt)\"", "property", "vt:lpwstr"),
        ("Properties xmlns=\"\(custom)\"", "property", "vt:lpwstr xmlns:vt=\"\(vt)\""),
        ("c:Properties xmlns:c=\"\(custom)\"", "property xmlns=\"\(custom)\"", "lpwstr xmlns=\"\(vt)\""),
        ("Properties xmlns=\"\(custom)\" xmlns:vt=\"\(vt)\"", "c:property xmlns:c='\(custom)'", "vt:lpwstr"),
    ]) func aCustomPropertyIsFoundInEveryStyle(root: String, property: String, value: String) throws {
        func xml(client: String?) -> String {
            let values = [("Client", client), ("Project", "Atlas")].compactMap { name, text in text.map { (name, $0) } }
            return element(root, values.map { name, text in element("\(property) name=\"\(name)\" pid=\"2\"", element(value, text)) }.joined())
        }
        func write(_ client: String?) throws -> [UInt8] {
            try OOXML.write(document("custom", xml(client: "Example Ltd")), changes: [OfficeChange(group: OfficeSection.custom, name: "Client", value: client)])
        }
        #expect(try part("custom", of: write("Example GmbH")) == xml(client: "Example GmbH"))
        #expect(try part("custom", of: write(nil)) == xml(client: nil))
    }

    // MARK: A real workbook

    @Test(arguments: [SanitizePreset.stripAll, .legalClean]) func aWorkbookFromOpenpyxlIsCleaned(preset: SanitizePreset) async throws {
        let source = try Support.copy("Openpyxl.xlsx")
        let folder = source.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try [UInt8](Data(contentsOf: source))
        let sections = try await MetadataFile.load(source, exiftool: Support.exiftool)
        #expect(Support.value(sections, "Author") == "Avery Example")
        #expect(Support.value(sections, "Client") == "Example Ltd")

        let plan = BatchPlanner.planPreset(url: source, sections: sections, hasRemovableHistory: false, preset: preset)
        let copy = folder.appendingPathComponent("clean.xlsx")
        let remaining = try await MetadataFile.exportCleanCopy(from: source, to: copy, changes: plan.changes, exiftool: Support.exiftool)
        #expect(remaining.isEmpty)
        #expect(try [UInt8](Data(contentsOf: source)) == before)

        let after = try [UInt8](Data(contentsOf: copy))
        let result = try shown(in: after)
        #expect(result["Author"] == nil && result["LastModifiedBy"] == nil)
        #expect((result["CreateDate"] == nil && result["ModifyDate"] == nil) == (preset == .stripAll), "the legal preset keeps the dates")
        let a = try ZipArchive(bytes: before), b = try ZipArchive(bytes: after)
        #expect(a.entries.map(\.name) == b.entries.map(\.name))
        for entry in a.entries where !entry.name.hasPrefix("docProps/") {
            #expect(Support.rawRegion(before, entry) == b.entry(named: entry.name).map { Support.rawRegion(after, $0) }, "\(entry.name) changed")
        }
    }

    // MARK: Helpers

    private func document(_ part: String, _ xml: String) throws -> [UInt8] {
        try ZipArchive(bytes: [UInt8](Data(contentsOf: Support.fixture("OOXML.docx")))).patched(["docProps/\(part).xml": Array(xml.utf8)])
    }

    private func write(_ bytes: [UInt8], _ property: String, _ value: String?) throws -> [UInt8] {
        try OOXML.write(bytes, changes: [OfficeChange(group: OfficeSection.summary, name: property, value: value)])
    }

    private func part(_ part: String, of bytes: [UInt8]) throws -> String {
        String(decoding: try #require(try ZipArchive(bytes: bytes).read("docProps/\(part).xml")), as: UTF8.self)
    }

    /// The four properties as they are read, without those that are missing.
    private func shown(in bytes: [UInt8]) throws -> [String: String] {
        let found = try OOXML.read(bytes).filter { $0.section == OfficeSection.summary && Self.properties.contains($0.name) && !$0.value.isEmpty }
        return Dictionary(uniqueKeysWithValues: found.map { ($0.name, $0.value) })
    }

    /// Dates are shown in the Mac's time zone.
    private func asShown(_ value: String) -> String { DateText.parse(value).map { DateText.display($0) } ?? value }
}

/// An element, given what stands between the angle brackets of its start tag.
private func element(_ tag: String, _ body: String) -> String { "<\(tag)>\(body)</\(tag.prefix { !$0.isWhitespace })>" }
