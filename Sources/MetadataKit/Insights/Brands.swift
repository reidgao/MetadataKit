import Foundation

/// Which brand a maker or software field names, so the interface can show its mark.
public enum Brand: Equatable, Sendable {
    /// An app that may be installed on this Mac, by bundle identifier, most specific first.
    case app([String])
    /// A logo bundled with the app (from Simple Icons), by its slug.
    case logo(String)
    /// Apple, drawn with the system's own symbol.
    case apple
}

public enum Brands {
    /// The brands a field's value names, best first: an installed app's own icon beats a bundled logo.
    public static func candidates(for field: Field, value: String) -> [Brand] {
        guard !value.isEmpty, let kind = Findings.kind(of: field.id) else { return [] }
        switch kind {
        case .device where makerFields.contains(field.id.name):
            if names(value, ["Apple"]) { return [.apple] }
            return makers.filter { names(value, $0.words) }.map { .logo($0.slug) }
        case .software:
            return apps.filter { names(value, $0.words) }.map { .app($0.bundleIDs) }
                + software.filter { names(value, $0.words) }.map { .logo($0.slug) }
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
        (["Nikon"], "nikon"), (["Sony"], "sony"), (["Fujifilm", "Fuji Photo Film"], "fujifilm"), (["Panasonic"], "panasonic"),
        (["Leica"], "leica"), (["Samsung"], "samsung"), (["Google"], "google"), (["Huawei"], "huawei"),
        (["Xiaomi", "Redmi"], "xiaomi"), (["OnePlus"], "oneplus"), (["OPPO"], "oppo"), (["vivo"], "vivo"), (["Honor"], "honor"),
        (["Motorola"], "motorola"), (["DJI"], "dji"), (["Insta360", "Arashi Vision"], "insta360"), (["Kodak"], "kodak"),
        (["Nokia", "HMD Global"], "nokia"), (["LG Electronics", "LGE", "LG"], "lg"), (["Meizu"], "meizu"),
        (["Epson"], "epson"), (["HP", "Hewlett-Packard"], "hp"), (["Garmin"], "garmin"),
    ]

    private static let apps: [(words: [String], bundleIDs: [String])] = [
        (["Word"], ["com.microsoft.Word"]),
        (["Excel"], ["com.microsoft.Excel"]),
        (["PowerPoint"], ["com.microsoft.Powerpoint"]),
        (["Outlook"], ["com.microsoft.Outlook"]),
        (["Lightroom"], ["com.adobe.lightroomCC", "com.adobe.Lightroom"]),
        (["Photoshop"], ["com.adobe.Photoshop"]),
        (["Illustrator"], ["com.adobe.illustrator"]),
        (["InDesign"], ["com.adobe.InDesign"]),
        (["Distiller"], ["com.adobe.distiller"]),
        (["Acrobat", "Adobe PDF"], ["com.adobe.Acrobat.Pro", "com.adobe.Reader"]),
        (["Pixelmator"], ["com.pixelmatorteam.pixelmator.x"]),
        (["Affinity Photo"], ["com.seriflabs.affinityphoto2", "com.seriflabs.affinityphoto"]),
        (["Final Cut"], ["com.apple.FinalCut"]),
        (["Logic Pro"], ["com.apple.logic10"]),
        (["DaVinci Resolve"], ["com.blackmagic-design.DaVinciResolve"]),
        (["Pages"], ["com.apple.iWork.Pages"]),
        (["Numbers"], ["com.apple.iWork.Numbers"]),
        (["Keynote"], ["com.apple.iWork.Keynote"]),
        (["Quartz PDFContext", "Preview"], ["com.apple.Preview"]),
        (["Photos"], ["com.apple.Photos"]),
        (["Figma"], ["com.figma.Desktop"]),
        (["Blender"], ["org.blenderfoundation.blender"]),
        (["Skia/PDF", "Chrome"], ["com.google.Chrome"]),
        (["Safari"], ["com.apple.Safari"]),
        (["LibreOffice"], ["org.libreoffice.script"]),
    ]

    /// Logos for software whose app may not be installed.
    private static let software: [(words: [String], slug: String)] = [
        (["LibreOffice"], "libreoffice"), (["Blender"], "blender"), (["Figma"], "figma"), (["DaVinci Resolve"], "davinciresolve"),
        (["Skia/PDF", "Chrome"], "googlechrome"), (["VSCO"], "vsco"), (["Google"], "google"),
    ]

    /// Every bundled logo, so the app and its tests can check each one is there.
    public static var logos: Set<String> { Set(makers.map(\.slug) + software.map(\.slug)) }
}
