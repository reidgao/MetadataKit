import Foundation

/// What a provider may receive beyond the fields every reading needs.
public struct RemoteSharing: Sendable, Equatable {
    /// Names of people and companies, e-mail addresses and phone numbers, which stay on the Mac unless the person
    /// chooses to send them.
    public var includesPeople: Bool

    public init(includesPeople: Bool = false) {
        self.includesPeople = includesPeople
    }

    public static let standard = RemoteSharing()
}

/// The part of a file's metadata that may leave the Mac for a provider: an explicit allowlist of fields that say
/// what the file is, which app and device made it, and when. The file name, locations, serial numbers and other
/// identifiers, paths, web addresses, extended attributes and recorded changes are never sent; names and e-mail
/// addresses only when the person chose to.
public enum RemotePayload {
    /// The file as a provider sees it: "document" with its extension, which names the format and nothing else.
    public static func fileName(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        let plain = !ext.isEmpty && ext.count <= 8 && ext.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
        return plain ? "document.\(ext.lowercased())" : "document"
    }

    /// The sections with only the fields a provider may receive. A field is also withheld when its value repeats
    /// the file's name or, unless the sharing includes people, the name of someone the file names elsewhere.
    public static func sections(_ sections: [FieldSection], fileName: String, sharing: RemoteSharing) -> [FieldSection] {
        let withheld = withheldText(in: sections, fileName: fileName, sharing: sharing)
        return sections.compactMap { section in
            var kept = section
            kept.fields = section.fields.filter { field in
                guard allows(field, sharing: sharing) else { return false }
                let value = folded(field.value)
                return !withheld.contains { value.contains($0) }
            }
            return kept.fields.isEmpty ? nil : kept
        }
    }

    public static func allows(_ field: Field, sharing: RemoteSharing) -> Bool {
        guard field.kind != .binary, !field.value.isEmpty, !excludedGroups.contains(where: field.id.group.hasPrefix) else { return false }
        let isPerson = Findings.kind(of: field.id) == .people
        guard allowedNames.contains(field.id.name) || SoftwareBrand.accepts(field.id) || (isPerson && sharing.includesPeople) else {
            return false
        }
        // XMP's Creator is a person, PDF's the app that made it.
        if isPerson && !sharing.includesPeople { return false }
        return !reveals(field, sharing: sharing)
    }

    /// Whether a value names a place the file was stored or fetched from, or a person the sharing leaves out.
    private static func reveals(_ field: Field, sharing: RemoteSharing) -> Bool {
        let personal: Set<Detail.Kind> = sharing.includesPeople ? [] : [.email, .phone]
        let found = Details.find(in: [FieldSection(title: "", fields: [field])]).map(\.kind)
        return found.contains { [.web, .account, .server, .location].contains($0) || personal.contains($0) }
            || field.value.range(of: #"(^|[\s"'(])(/|~/|[A-Za-z]:\\|\\\\)[^\s]"#, options: .regularExpression) != nil
    }

    /// The file name's stem and, unless people are shared, the names of people in the file, folded for comparison.
    /// Pages and Word put the file name in a PDF's title; face tags are copied into the keywords.
    private static func withheldText(in sections: [FieldSection], fileName: String, sharing: RemoteSharing) -> [String] {
        var texts = [(fileName as NSString).deletingPathExtension]
        if !sharing.includesPeople {
            let people = sections.flatMap(\.fields).filter {
                $0.kind != .binary && Findings.kind(of: $0.id) == .people && !organizationNames.contains($0.id.name)
            }
            texts += PhotoPeople.extract(from: sections)
            texts += people.flatMap { [$0.value] + $0.value.components(separatedBy: CharacterSet(charactersIn: ",;|<>\n")) }
        }
        let folded = texts.map(folded).filter { text in
            // The name the app gives every file says nothing; short fragments would withhold unrelated values.
            text != "document" && text.count >= (text.unicodeScalars.allSatisfy(\.isASCII) ? 3 : 2)
        }
        return Array(Set(folded))
    }

    /// Letters and digits only, in lower case, so "Tax-Return_2026" and "tax return 2026" compare equal.
    private static func folded(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    /// People fields that name an organisation or a notice, whose words also name the app or device that made the file.
    private static let organizationNames: Set<String> = ["Company", "Copyright", "CopyrightNotice", "Rights"]

    /// Groups that describe the file system, the Mac's own records about the file, or properties people define.
    private static let excludedGroups = ["System", "File", "XAttr", "Custom", "ICC", PhotoPeople.sidecarSectionTitle]

    /// Fields that say what the file is, which app and device made it, how and when. Nothing here holds a
    /// location, a serial number or a document identifier.
    private static let allowedNames: Set<String> = [
        // What it is
        "Title", "Subject", "Description", "ImageDescription", "Keywords", "Headline", "Category", "Language",
        "Album", "Genre", "Track", "Year", "Rating", "PDFVersion", "Encryption", "DocSecurity", "Linearized",
        "PageCount", "Pages", "Words", "Characters", "CharactersWithSpaces", "Paragraphs", "Lines", "Slides",
        "ImageSize", "ImageWidth", "ImageHeight", "Megapixels", "Duration", "MediaDuration",
        // Which app and device
        "Application", "AppVersion", "Make", "Model", "LensMake", "LensModel", "LensID", "DeviceManufacturer", "DeviceModel",
        // When, and how often it was edited
        "CreateDate", "ModifyDate", "DateTimeOriginal", "DateCreated", "ContentCreateDate", "MetadataDate", "Creation-date",
        "LastPrinted", "Print-date", "RevisionNumber", "TotalEditTime", "Editing-duration", "Editing-cycles", "EditingSessions",
        // How it was recorded
        "ExposureTime", "ShutterSpeed", "FNumber", "Aperture", "ISO", "FocalLength", "FocalLengthIn35mmFormat", "Flash",
        "WhiteBalance", "ExposureProgram", "ExposureMode", "ExposureCompensation", "MeteringMode", "SceneCaptureType",
        "Orientation", "VideoFrameRate", "AudioFormat", "AudioBitrate", "AudioChannels", "AudioSampleRate", "SampleRate",
        "AvgBitrate", "CompressorName",
    ]
}
