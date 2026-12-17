import Testing
@testable import MetadataKit

@Suite struct BrandsTests {
    private static func field(_ group: String, _ name: String) -> Field {
        Field(id: FieldID(group: group, name: name), value: "", isEditable: true, isDeletable: true)
    }

    @Test(arguments: [
        ("Make", "FUJIFILM", Brand.logo("fujifilm")), ("Make", "NIKON CORPORATION", .logo("nikon")),
        ("Make", "SONY", .logo("sony")), ("Make", "Xiaomi", .logo("xiaomi")), ("Make", "Apple", .apple),
        ("Make", "LG Electronics", .logo("lg")), ("LensMake", "Leica Camera AG", .logo("leica")),
        ("Make", "EASTMAN KODAK COMPANY", .logo("kodak")), ("Make", "DJI", .logo("dji")),
        ("Make", "Canon", .logo("canon")), ("LensMake", "Carl Zeiss AG", .logo("zeiss")),
        ("Make", "GoPro", .logo("gopro")), ("Make", "RICOH COMPANY, LTD.", .logo("ricoh")),
        ("Make", "Hasselblad", .logo("hasselblad")),
        ("Make", "Redmi", .logo("redmi")), ("Make", "iQOO", .logo("iqoo")),
        ("Make", "realme", .logo("realme")), ("Make", "nubia", .logo("nubia")),
    ])
    func makersHaveLogos(name: String, value: String, brand: Brand) {
        #expect(Brands.candidates(for: Self.field("IFD0", name), value: value).first == brand)
    }

    @Test(arguments: ["Make", "LensMake", "DeviceManufacturer"])
    func oversizedMakerSkipsEvenAnEarlyMatch(_ name: String) {
        let field = Self.field("IFD0", name)
        let value = "Canon " + String(repeating: "x", count: 1024 - "Canon ".utf8.count)
        #expect(Brands.candidates(for: field, value: value) == [.logo("canon")])
        #expect(Brands.candidates(for: field, value: value + "x").isEmpty)
    }

    @Test func softwareLimitCountsBytesBeforeSplittingCharacters() {
        // Combining marks can make one character longer than a whole ordinary product name.
        let value = "Adobe Photoshop 1.0 a" + String(repeating: "\u{301}", count: 512)
        #expect(SoftwareBrand.identify(value) == nil)
        #expect(Brands.candidates(for: Self.field("XMP-xmp", "CreatorTool"), value: value).isEmpty)
    }

    @Test func everySoftwareAliasMapsToExactlyOneIcon() {
        let entries = SoftwareBrand.entries
        #expect(Set(entries.map(\.product.iconID)).count == entries.count)
        for entry in entries {
            for name in entry.aliases {
                #expect(SoftwareBrand.identify(name) == entry.product, "\(name)")
                #expect(SoftwareBrand.identify(name + " 16.2 (Mac)") == entry.product, "\(name)")
            }
        }
    }

    @Test(arguments: [
        ("XML", "Application", "Microsoft Macintosh Word", "word"),
        ("PDF", "Creator", "Pages 14.1", "pages"),
        ("XMP-xmp", "CreatorTool", "Claude Code 2.1.1", "claude"),
        ("IFD0", "Software", "OpenAI Codex CLI 0.115", "codex"),
        ("IFD0", "Software", "Adobe Photoshop Lightroom Classic 14.1", "lightroom-classic"),
        ("IFD0", "Software", "Adobe Photoshop Lightroom 6.3", "lightroom"),
        ("XMP-xmpMM", "HistorySoftwareAgent", "Adobe Photoshop 2027 (Macintosh)", "photoshop"),
        ("PDF", "Producer", "Skia/PDF m120", "skia"),
        ("PDF", "Producer", "macOS Version 26.1 (Build 25B78) Quartz PDFContext", "quartz"),
        ("Matroska", "WritingApp", "DaVinci Resolve Studio 20", "davinciresolve"),
        ("QuickTime", "Software", "剪映专业版", "capcut"),
    ])
    func recognisesSoftwareInContext(group: String, name: String, value: String, icon: String) {
        let candidates = Brands.candidates(for: Self.field(group, name), value: value)
        guard case .app(let app) = candidates.first else { Issue.record("Missing \(icon)"); return }
        #expect(app.iconID == icon)
    }

    @Test(arguments: [
        ("XMP-dc", "Creator", "Claude"), ("PDF", "Author", "Codex"), ("XML", "Template", "Word"),
        ("ID3v2_4", "Producer", "Claude"), ("PDF", "Creator", "WordPerfect"),
        ("IFD0", "Software", "Pages from the handbook"), ("PDF", "Producer", "CodexTools"),
        ("EXIF", "Software", "My Claude copy"), ("PDF", "Creator", "Claude Monet"),
        ("XML", "Application", "1.0"), ("XMP-xmp", "CreatorTool", "Unknown"),
    ])
    func neverGuessesFromNamesOrProse(group: String, name: String, value: String) {
        #expect(Brands.candidates(for: Self.field(group, name), value: value).isEmpty)
    }

    @Test func currentAndStandaloneEditions() {
        #expect(SoftwareBrand.identify("Pages")?.bundleIDs.contains("com.apple.Pages") == true)
        #expect(SoftwareBrand.identify("Claude")?.bundleIDs.contains("com.anthropic.claudefordesktop") == true)
        #expect(SoftwareBrand.identify("DaVinci Resolve")?.bundleIDs.contains("com.blackmagic-design.DaVinciResolveLite") == true)
        #expect(SoftwareBrand.identify("Word")?.bundleIDs == ["com.microsoft.Word"])
        #expect(SoftwareBrand.identify("Skia/PDF")?.bundleIDs.isEmpty == true)
    }

    @Test(arguments: [
        ("Make", "Unknown"),               // no logo available
        ("Model", "FUJIFILM X-T5"),        // a model is not a maker field
        ("Artist", "Sony Lee"),            // a person, not a device
        ("Software", "WordPerfect 8"),     // whole words only
        ("Make", "LGE Software Lab Ltd. Vivobook"), // "vivo" inside a word does not count
    ])
    func othersHaveNone(name: String, value: String) {
        let brands = Brands.candidates(for: Self.field("IFD0", name), value: value)
        #expect(!brands.contains(.logo("vivo")))
        if name != "Make" || value == "Unknown" { #expect(brands.isEmpty, "\(value)") }
    }
}
