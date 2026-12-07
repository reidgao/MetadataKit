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
    ])
    func makersHaveLogos(name: String, value: String, brand: Brand) {
        #expect(Brands.candidates(for: Self.field("IFD0", name), value: value).first == brand)
    }

    @Test func softwarePrefersTheInstalledApp() {
        let word = Brands.candidates(for: Self.field("XML", "Application"), value: "Microsoft Macintosh Word")
        #expect(word == [.app(["com.microsoft.Word"])])
        let chrome = Brands.candidates(for: Self.field("PDF", "Producer"), value: "Skia/PDF m120")
        #expect(chrome == [.app(["com.google.Chrome"]), .logo("googlechrome")])
    }

    @Test(arguments: [
        ("Make", "Canon"),                 // no logo available
        ("Model", "FUJIFILM X-T5"),        // a model is not a maker field
        ("Artist", "Sony Lee"),            // a person, not a device
        ("Software", "WordPerfect 8"),     // whole words only
        ("Make", "LGE Software Lab Ltd. Vivobook"), // "vivo" inside a word does not count
    ])
    func othersHaveNone(name: String, value: String) {
        let brands = Brands.candidates(for: Self.field("IFD0", name), value: value)
        #expect(!brands.contains(.logo("vivo")) && !brands.contains(.app(["com.microsoft.Word"])))
        if name != "Make" || value == "Canon" { #expect(brands.isEmpty, "\(value)") }
    }
}
