import Foundation

/// A part of the metadata read on its own, so each reading sees all of its fields within the model's limits.
public enum Topic: String, CaseIterable, Identifiable, Sendable {
    /// Who made the file, with which software, and where it came from.
    case origin
    /// What happened to the file over time.
    case history
    /// What the file says about its own content.
    case content
    /// The device and settings that recorded a photo, audio or video.
    case capture
    /// Where it was made.
    case location

    public var id: String { rawValue }

    /// The topics this metadata has something to say about.
    public static func available(in sections: [FieldSection], evidence: Evidence = Evidence()) -> [Topic] {
        allCases.filter { topic in
            if topic == .history && !evidence.changes.isEmpty { return true }
            return topic.fields(in: sections).count >= (topic == .capture ? 2 : 1)
        }
    }

    /// The fields the reading sees, most telling first.
    public func fields(in sections: [FieldSection]) -> [Field] {
        let all = sections.flatMap(\.fields).filter { !$0.value.isEmpty && $0.id.copy == 0 && !$0.id.group.hasPrefix("ICC") }
        let findings = Findings.analyze(sections)
        func found(_ kinds: Finding.Kind...) -> [Field] {
            let ids = Set(findings.filter { kinds.contains($0.kind) }.flatMap(\.fields))
            return all.filter { ids.contains($0.id) }
        }
        func named(_ names: Set<String>) -> [Field] { all.filter { names.contains($0.id.name) } }
        switch self {
        case .origin:
            return unique(found(.people, .software, .origin) + named(Self.originNames))
        case .history:
            let dated = all.filter { $0.kind == .date && !Self.meaninglessDates.contains($0.id.name) }
                .compactMap { f in DateText.parse(f.value).map { (f, $0) } }
                .sorted { $0.1 < $1.1 }
                .map(\.0)
            return unique(dated + found(.history) + named(Self.historyNames) + found(.software, .origin, .identifiers))
        case .content:
            return unique(named(Self.contentNames))
        case .capture:
            let makerNotes = all.filter { FieldCatalog.isMakerNotes($0.id.group) }
            return unique(found(.device) + named(Self.captureNames) + makerNotes)
        case .location:
            let fields = found(.location)
            return unique(fields.filter { ["GPSPosition", "GPSCoordinates"].contains($0.id.name) } + fields)
        }
    }

    /// What the reading is asked to do.
    var task: String {
        switch self {
        case .origin:
            "Explain where this file comes from: who made or edited it, which people, companies, software and devices are named, and any download source."
        case .history:
            "Tell the story of this file over time. Where the facts record changes, start with them, in the order they are listed: give each one its own sentence that says exactly what was changed from what to what, by whom and when. Then tell the rest of the story, oldest first. Use full sentences that name the dates and say what happened, for example: \"The document was created on 1999-03-02 and saved again the same day with SomeApp 2.\" Say who did it and with which software where the facts say so. Then add careful inferences that connect the events where the cited facts support them, such as that it was edited later in another app or that it was copied."
        case .content:
            "Explain what the metadata says about the file's content: its title, subject, description, keywords, language, size or length, and similar."
        case .capture:
            "Explain how this was recorded, in plain words: the device and lens, and what the settings say about the conditions, such as light, flash or zoom."
        case .location:
            "Explain where this file was made according to the metadata, and how precise that location is."
        }
    }

    private func unique(_ fields: [Field]) -> [Field] {
        var seen = Set<FieldID>()
        return fields.filter { seen.insert($0.id).inserted }
    }

    private static let originNames: Set<String> = [
        "Company", "Manager", "Template", "HostComputer", "Application", "AppVersion", "Producer", "Creator", "CreatorTool",
        "Software", "Generator", "MetaGenerator", "Identification", "Copyright", "Rights", "Credit", "Source", "Encoder",
        "Owner", "OwnerName", "LastModifiedBy", "Initial-creator", "LastSavedBy", "CurrentUser",
    ]

    private static let historyNames: Set<String> = [
        "RevisionNumber", "TotalEditTime", "Editing-duration", "Editing-cycles", "EditingSessions",
        "LastPrinted", "Print-date", "LastModifiedBy", "LastSavedBy", "Author", "Creator", "Artist", "Initial-creator",
    ]

    /// Dates that say nothing about the file's story: when it was last read, a ZIP's placeholder date.
    private static let meaninglessDates: Set<String> = ["FileAccessDate", "FileInodeChangeDate", "ZipModifyDate"]

    private static let contentNames: Set<String> = [
        "Title", "Subject", "Keywords", "Description", "Comments", "Category", "ContentStatus", "Language", "Pages",
        "PageCount", "Words", "Characters", "CharactersWithSpaces", "Lines", "Paragraphs", "Slides", "Notes", "HiddenSlides",
        "TitlesOfParts", "HeadingPairs", "ImageDescription", "Caption-Abstract", "Headline", "ObjectName", "UserComment",
        "Rating", "Label", "Album", "Genre", "Track", "Year", "Duration", "ImageSize", "Megapixels", "FileType",
        "PDFVersion", "Encryption", "Linearized", "Comment",
    ]

    private static let captureNames: Set<String> = [
        "Make", "Model", "LensMake", "LensModel", "LensID", "LensInfo", "Lens", "ExposureTime", "ShutterSpeed", "FNumber",
        "Aperture", "ISO", "FocalLength", "FocalLengthIn35mmFormat", "FOV", "Flash", "WhiteBalance", "ExposureProgram",
        "ExposureMode", "ExposureCompensation", "MeteringMode", "SceneCaptureType", "LightValue", "DigitalZoomRatio",
        "Orientation", "ImageSize", "Megapixels", "VideoFrameRate", "AudioChannels", "AudioSampleRate", "AvgBitrate",
        "CompressorName", "Duration", "RelativeAltitude", "GimbalPitchDegree",
    ]
}
