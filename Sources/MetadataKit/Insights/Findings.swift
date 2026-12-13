import Foundation

/// Something in the metadata a person may not want to share, found by fixed rules so it works
/// without Apple Intelligence and can be tested.
public struct Finding: Identifiable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case location, people, device, software, origin, history, preview, identifiers
    }

    public struct Item: Hashable, Sendable {
        public var field: Field
        public var value: String
    }

    public var kind: Kind
    /// Every field that carries this information, in display order.
    public var fields: [FieldID]
    /// The fields that can be removed.
    public var removable: [FieldID]
    /// Fields that stay in the file whatever is removed. Later copies of a tag go with the first.
    public var permanent: [FieldID] {
        let gone = Set(removable)
        return fields.filter { !gone.contains($0) && !gone.contains(FieldID(group: $0.group, name: $0.name)) }
    }
    /// A few representative fields with their values, most telling first, without repeating a value.
    public var items: [Item]
    /// Where a location finding points, when it can be placed on a map.
    public var coordinate: GeoPoint?
    public var values: [String] { items.map(\.value) }
    public var id: Kind { kind }
}

public enum Findings {
    private static let rules: [(Finding.Kind, @Sendable (FieldID) -> Bool)] = [
        (.location, { id in
            id.name.hasPrefix("GPS") || ["City", "State", "Country", "Location", "Sub-location", "Province-State",
                                         "Country-PrimaryLocationName", "LocationInformation", "LocationName"].contains(id.name)
        }),
        (.people, { id in
            if id.group == "PDF" && id.name == "Creator" { return false }
            if PhotoPeople.findingTagNames.contains(id.name) { return true }
            return ["Author", "Artist", "By-line", "LastModifiedBy", "OwnerName", "CameraOwnerName", "Manager", "Company",
                    "Writer-Editor", "CaptionWriter", "AuthorsPosition", "Copyright", "CopyrightNotice", "Rights",
                    "Creator", "Contributor", "AlbumArtist", "Composer", "Initial-creator", "Printed-by",
                    "LastSavedBy", "CommentBy", "CurrentUser"].contains(id.name)
        }),
        (.device, { id in
            ["Make", "Model", "LensMake", "LensModel", "LensID", "SerialNumber", "BodySerialNumber", "LensSerialNumber",
             "InternalSerialNumber", "CameraSerialNumber", "HostComputer", "DeviceManufacturer", "DeviceModel"].contains(id.name)
        }),
        (.software, { id in
            (id.group == "PDF" && id.name == "Creator")
                || ["Software", "CreatorTool", "Application", "AppVersion", "Producer", "Encoder", "Template",
                    "HistorySoftwareAgent", "Generator", "MetaGenerator", "Identification"].contains(id.name)
        }),
        (.origin, { id in
            ["WhereFroms", "com.apple.metadata:kMDItemWhereFroms", "HyperlinkBase", "WebStatement",
             "com.apple.metadata:kMDItemDownloadedDate"].contains(id.name)
        }),
        (.history, { id in
            ["RevisionNumber", "TotalEditTime", "Editing-duration", "Editing-cycles", "EditingSessions",
             "LastPrinted", "Print-date", "MetadataDate", "TrackRevisions"].contains(id.name) || id.name.hasPrefix("History")
        }),
        (.preview, { id in
            ["Thumbnail", "ThumbnailImage", "PreviewImage", "JpgFromRaw", "OtherImage", "Picture", "CoverArt"].contains(id.name)
        }),
        (.identifiers, { id in
            ["ImageUniqueID", "DocumentID", "InstanceID", "OriginalDocumentID", "DerivedFromDocumentID", "Identifier",
             "ContentIdentifier", "MediaGroupUUID", "DocumentNumber", "RootSessionID"].contains(id.name)
        }),
    ]

    /// The kind of sensitive information a field carries, if any.
    public static func kind(of id: FieldID) -> Finding.Kind? {
        rules.first { $0.1(id) }?.0
    }

    /// Groups that merely restate other tags (Composite), describe the file system, or describe a colour profile.
    private static func isIgnored(_ group: String) -> Bool {
        ["Composite", "File", "System"].contains(group) || group.hasPrefix("ICC")
    }

    /// Fields that only qualify another field, such as "North" for a latitude.
    private static func isQualifier(_ id: FieldID) -> Bool {
        id.name.hasSuffix("Ref") || ["GPSVersionID", "GPSMapDatum", "GPSStatus", "GPSMeasureMode", "GPSDifferential"].contains(id.name)
    }

    public static func analyze(_ sections: [FieldSection]) -> [Finding] {
        let all = sections.flatMap(\.fields).filter { !$0.value.isEmpty }
        let fields = all.filter { !isIgnored($0.id.group) }
        // The combined position reads better than its parts and is what a map needs.
        let position = all.first { ["GPSPosition", "GPSCoordinates"].contains($0.id.name) && GeoCoordinate.parse($0.value) != nil }
        var result: [Finding] = []
        for (kind, matches) in rules {
            let hits = fields.filter { matches($0.id) }
            guard !hits.isEmpty else { continue }
            var candidates = hits.filter { $0.kind != .binary && !isQualifier($0.id) } + hits.filter { $0.kind != .binary && isQualifier($0.id) }
            if kind == .location, let position { candidates.insert(position, at: 0) }
            var items: [Finding.Item] = []
            for f in candidates {
                let v = f.value.count > 80 ? String(f.value.prefix(80)) + "…" : f.value
                if !items.contains(where: { $0.value == v }) { items.append(.init(field: f, value: v)) }
            }
            if items.isEmpty, let f = hits.first { items = [.init(field: f, value: f.value)] }
            result.append(Finding(
                kind: kind, fields: hits.map(\.id), removable: hits.filter(\.isDeletable).map(\.id), items: Array(items.prefix(4)),
                coordinate: kind == .location ? position.flatMap { GeoCoordinate.parse($0.value) } : nil))
        }
        return result
    }
}

public struct GeoPoint: Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double

    /// The point in Apple Maps, with a pin.
    public var mapsURL: URL? {
        URL(string: "https://maps.apple.com/?ll=\(latitude),\(longitude)&q=\(latitude),\(longitude)")
    }
}

/// Decimal coordinates from ExifTool's "31 deg 13' 48.00\" N, 121 deg 28' 12.00\" E" style.
public enum GeoCoordinate {
    public static func parse(_ text: String) -> GeoPoint? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first, let second = parts.dropFirst().first, let lat = component(first), let lon = component(second),
              abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return GeoPoint(latitude: lat, longitude: lon)
    }

    private static let componentRegex = try? NSRegularExpression(
        pattern: "^\\s*(-?[\\d.]+)(?:\\s*deg\\s*([\\d.]+)'(?:\\s*([\\d.]+)\")?)?\\s*([NSEW])?\\s*$")

    public static func component(_ text: String) -> Double? {
        let ns = text as NSString
        guard let m = componentRegex?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func part(_ k: Int) -> String? { m.range(at: k).location == NSNotFound ? nil : ns.substring(with: m.range(at: k)) }
        guard let degrees = part(1), let d = Double(degrees), d.isFinite else { return nil }
        var v = abs(d) + (Double(part(2) ?? "0") ?? 0) / 60 + (Double(part(3) ?? "0") ?? 0) / 3600
        if d < 0 || part(4) == "S" || part(4) == "W" { v = -v }
        return v
    }
}
