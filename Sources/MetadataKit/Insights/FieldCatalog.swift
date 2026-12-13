import Foundation

/// Which fields most people care about. Everything else is detail that stays folded away.
public enum FieldCatalog {
    private static let commonNames: Set<String> = [
        // Documents
        "Title", "Subject", "Author", "Keywords", "Comments", "Category", "Company", "Manager", "LastModifiedBy",
        "CreateDate", "ModifyDate", "LastPrinted", "Application", "TotalEditTime", "Editing-duration", "Editing-cycles",
        "RevisionNumber", "EditingSessions", "Initial-creator", "Generator", "Creation-date", "Print-date",
        "LastSavedBy", "CommentBy", "Language", "Description", "Template", "DocSecurity",
        "PageCount", "Pages", "Words", "Characters", "Paragraphs", "Lines", "Slides", "Encryption", "Creator", "Producer",
        // Photos
        "Make", "Model", "LensModel", "LensMake", "Software", "Artist", "Copyright", "ImageDescription", "Orientation",
        "DateTimeOriginal", "OffsetTimeOriginal", "ExposureTime", "FNumber", "ISO", "FocalLength", "Flash",
        "SerialNumber", "BodySerialNumber", "LensSerialNumber", "InternalSerialNumber", "OwnerName", "CameraOwnerName",
        "UserComment", "GPSLatitude", "GPSLongitude", "GPSAltitude", "GPSPosition", "GPSDateStamp", "GPSImgDirection",
        "ImageSize", "ImageWidth", "ImageHeight", "Megapixels", "HostComputer",
        // XMP / IPTC / People & Face Regions
        "Rights", "CreatorTool", "MetadataDate", "Rating", "Label", "City", "State", "Country", "Headline", "Credit",
        "Source", "DateCreated", "WebStatement", "UsageTerms", "Location", "ObjectName", "Caption-Abstract",
        "By-line", "By-lineTitle", "CopyrightNotice", "Province-State", "Country-PrimaryLocationName",
        "Writer-Editor", "SpecialInstructions", "CaptionWriter", "AuthorsPosition",
        "PersonInImage", "PersonInImageName", "PersonInImageDescription",
        "RegionName", "RegionType", "RegionPersonDisplayName", "ImageRegionName",
        "People", "Personality", "HierarchicalSubject", "TagsList",
        // Audio and video
        "Album", "AlbumArtist", "Genre", "Year", "Track", "Composer", "Comment", "Duration", "Encoder",
        "AudioFormat", "AudioBitrate", "SampleRate", "AudioSampleRate", "AudioChannels", "ChannelMode",
        "AvgBitrate", "VideoFrameRate", "CompressorName", "MediaDuration",
        "GPSCoordinates", "ContentCreateDate", "LocationInformation", "Picture", "CoverArt",
        // File and system
        "FileType", "FileSize", "FileCreateDate", "FileModifyDate", "Thumbnail", "ThumbnailImage", "PreviewImage",
    ]

    /// Groups whose fields are all common: user-defined properties, companion sidecars, and macOS attributes.
    private static let commonGroups: Set<String> = ["Custom", "XAttr", PhotoPeople.sidecarSectionTitle]

    /// Groups that never hold anything most people need (camera internals, colour profiles…).
    private static let detailGroups: [String] = ["ICC", "MPF", "MPImage", "Adobe", "JFIF", "Photoshop", "APP", "Ducky"]

    public static func isCommon(_ field: Field) -> Bool {
        guard field.id.copy == 0 else { return false }
        if commonGroups.contains(field.id.group) { return true }
        if field.id.group == "XMP-drone-dji", ["RelativeAltitude", "GimbalPitchDegree"].contains(field.id.name) { return true }
        if detailGroups.contains(where: field.id.group.hasPrefix) || isMakerNotes(field.id.group) { return false }
        if field.id.group == "Composite" { return ["GPSPosition", "ImageSize", "Megapixels", "Duration"].contains(field.id.name) }
        if field.id.group == "File" { return ["FileType", "ImageSize", "Comment"].contains(field.id.name) }
        return commonNames.contains(field.id.name)
    }

    static func isMakerNotes(_ group: String) -> Bool {
        ["Canon", "Nikon", "Sony", "FujiFilm", "Olympus", "Panasonic", "Pentax", "Samsung", "Ricoh", "Sigma", "Casio",
         "Minolta", "Kodak", "Leica", "DJI", "GoPro", "Sanyo", "JVC", "Motorola", "Google", "Huawei", "Phase", "Reconyx",
         "FLIR", "Kyocera", "Nintendo", "Qualcomm", "MakerNotes", "Apple"].contains(where: group.hasPrefix)
    }
}
