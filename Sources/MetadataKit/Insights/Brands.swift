import Foundation

/// Which brand a maker or software field names, so the interface can show its mark.
public enum Brand: Equatable, Sendable {
    /// A product or engine named by the software metadata.
    case app(SoftwareBrand)
    /// A logo bundled with the host, by its slug.
    case logo(String)
    /// Apple, drawn with the system's own symbol.
    case apple
}

public enum Brands {
    /// Skip decorative matching on long metadata. Even one character can contain many UTF-8 bytes.
    public static let maxNameBytes = 1024

    /// The brands a field's value names, best first: an installed app's own icon beats a bundled logo.
    public static func candidates(for field: Field, value: String) -> [Brand] {
        guard !value.isEmpty, let kind = Findings.kind(of: field.id) else { return [] }
        switch kind {
        case .device where makerFields.contains(field.id.name):
            guard value.utf8.count <= maxNameBytes else { return [] }
            if names(value, ["Apple"]) { return [.apple] }
            return makers.filter { names(value, $0.words) }.map { .logo($0.slug) }
        case .software where SoftwareBrand.accepts(field.id):
            return SoftwareBrand.identify(value).map { [.app($0)] } ?? []
        default:
            return []
        }
    }

    private static let makerFields: Set<String> = ["Make", "DeviceManufacturer", "LensMake"]

    /// Whole-word, case-insensitive: "LG" names LG, but not "LGE Software".
    private static func names(_ value: String, _ words: [String]) -> Bool {
        words.contains { word in
            value.range(of: "(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: word))(?![\\p{L}\\p{N}])",
                        options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private static let makers: [(words: [String], slug: String)] = [
        (["Canon"], "canon"), (["Zeiss"], "zeiss"),
        (["GoPro"], "gopro"), (["Ricoh"], "ricoh"), (["Hasselblad"], "hasselblad"),
        (["Nikon"], "nikon"), (["Sony"], "sony"), (["Fujifilm", "Fuji Photo Film"], "fujifilm"), (["Panasonic"], "panasonic"),
        (["Leica"], "leica"), (["Samsung"], "samsung"), (["Google"], "google"), (["Huawei"], "huawei"),
        (["Xiaomi"], "xiaomi"), (["Redmi"], "redmi"), (["iQOO"], "iqoo"), (["realme"], "realme"), (["nubia"], "nubia"),
         (["OnePlus"], "oneplus"), (["OPPO"], "oppo"), (["vivo"], "vivo"), (["Honor"], "honor"),
        (["Motorola"], "motorola"), (["DJI"], "dji"), (["Insta360", "Arashi Vision"], "insta360"), (["Kodak"], "kodak"),
        (["Nokia", "HMD Global"], "nokia"), (["LG Electronics", "LGE", "LG"], "lg"), (["Meizu"], "meizu"),
        (["Epson"], "epson"), (["HP", "Hewlett-Packard"], "hp"), (["Garmin"], "garmin"),
    ]

    public static var logos: Set<String> { Set(makers.map(\.slug)) }
}
