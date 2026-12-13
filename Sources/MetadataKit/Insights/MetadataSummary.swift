import Foundation

/// Compact, human-readable metadata summary extracted from a file's loaded sections
/// for scannable folder-list display and instant multi-facet filtering (people, device, software, location, date).
public struct MetadataSummary: Equatable, Sendable {
    /// People appearing in photos (`PhotoPeople`) plus document/media creator & author names.
    public var people: [String]
    /// Concise camera or device label (e.g. `Apple iPhone 16 Pro`, `Canon EOS R5`).
    public var device: String?
    /// Primary authoring or processing software (e.g. `Adobe Photoshop 26.0`, `iOS 18.2`, `Microsoft Word`).
    public var software: String?
    /// Human-readable location label (e.g. `Tokyo, Japan` or compact coordinates `31.23°N, 121.47°E`).
    public var location: String?
    /// Compact capture or creation date string (`YYYY-MM-DD`).
    public var captureDate: String?

    public init(
        people: [String] = [],
        device: String? = nil,
        software: String? = nil,
        location: String? = nil,
        captureDate: String? = nil
    ) {
        self.people = people
        self.device = device
        self.software = software
        self.location = location
        self.captureDate = captureDate
    }

    public var isEmpty: Bool {
        people.isEmpty && device == nil && software == nil && location == nil && captureDate == nil
    }

    private static let ignoredGroups: Set<String> = ["Composite", "File", "System"]

    private static let authorTagPriority: [String] = [
        "Author", "Artist", "Creator", "By-line", "CameraOwnerName", "OwnerName",
        "LastModifiedBy", "LastSavedBy", "AlbumArtist", "Composer", "Writer-Editor",
    ]

    private static let softwareTagPriority: [String] = [
        "Software", "CreatorTool", "Application", "Creator", "Producer", "Encoder", "Generator",
    ]

    private static let dateTagPriority: [String] = [
        "DateTimeOriginal", "CreateDate", "MediaCreateDate", "CreationDate", "ContentCreateDate",
        "DateCreated", "TrackCreateDate",
    ]

    /// Extracts a concise folder-level summary from already-loaded sections and optional precomputed findings.
    public static func extract(from sections: [FieldSection], findings: [Finding]? = nil) -> MetadataSummary {
        let resolvedFindings = findings ?? Findings.analyze(sections)
        let nonSystemFields = sections
            .filter { !ignoredGroups.contains($0.title) && !$0.title.hasPrefix("ICC") }
            .flatMap(\.fields)
            .filter { $0.kind != .binary && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let people = extractPeople(from: sections, fields: nonSystemFields)
        let device = extractDevice(from: nonSystemFields)
        let software = extractSoftware(from: nonSystemFields)
        let location = extractLocation(from: nonSystemFields, findings: resolvedFindings)
        let captureDate = extractCaptureDate(from: nonSystemFields)

        return MetadataSummary(
            people: people,
            device: device,
            software: software,
            location: location,
            captureDate: captureDate
        )
    }

    // MARK: - People & Authors

    private static func extractPeople(from sections: [FieldSection], fields: [Field]) -> [String] {
        var names: [String] = []
        var seen: Set<String> = []

        func appendName(_ raw: String) {
            let trimmed = cleanScalar(raw)
            guard !trimmed.isEmpty, trimmed.count <= 80 else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                names.append(trimmed)
            }
        }

        // 1. Photo face / person tags first.
        for person in PhotoPeople.extract(from: sections) {
            appendName(person)
        }

        // 2. Document / photo author & owner tags (excluding PDF:Creator, which is software).
        for tag in authorTagPriority {
            for field in fields where field.id.name == tag {
                if field.id.group == "PDF" && field.id.name == "Creator" { continue }
                for part in splitValues(field.value) {
                    appendName(part)
                }
            }
        }
        return names
    }

    // MARK: - Device / Camera

    private static func extractDevice(from fields: [Field]) -> String? {
        let make = firstValue(named: ["Make", "DeviceManufacturer"], in: fields)
        let model = firstValue(named: ["Model", "DeviceModel", "HostComputer"], in: fields)

        if let model {
            guard let make else { return truncate(model, limit: 42) }
            let makeTokens = make.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            let modelLower = model.lowercased()
            // Avoid redundant prefixes such as "Canon Canon EOS R5" or "NIKON CORPORATION NIKON Z 8".
            if modelLower.hasPrefix(make.lowercased()) {
                return truncate(model, limit: 42)
            }
            if let brand = makeTokens.first, brand.count >= 3, modelLower.contains(brand) {
                return truncate(model, limit: 42)
            }
            return truncate("\(make) \(model)", limit: 42)
        }
        if let make {
            return truncate(make, limit: 42)
        }
        if let lens = firstValue(named: ["LensModel", "LensID"], in: fields) {
            return truncate(lens, limit: 42)
        }
        return nil
    }

    // MARK: - Software

    private static func extractSoftware(from fields: [Field]) -> String? {
        for tag in softwareTagPriority {
            for field in fields where field.id.name == tag {
                // Only treat `Creator` as software when it belongs to a PDF Info dictionary.
                if tag == "Creator" && field.id.group != "PDF" { continue }
                let value = cleanScalar(field.value)
                guard !value.isEmpty else { continue }
                return truncate(value, limit: 40)
            }
        }
        return nil
    }

    // MARK: - Location

    private static func extractLocation(from fields: [Field], findings: [Finding]) -> String? {
        let city = firstValue(named: ["City"], in: fields)
        let state = firstValue(named: ["State", "Province-State"], in: fields)
        let country = firstValue(named: ["Country", "Country-PrimaryLocationName"], in: fields)
        let spot = firstValue(named: ["Location", "Sub-location", "LocationName"], in: fields)

        var parts: [String] = []
        var seen: Set<String> = []
        for candidate in [spot, city, state, country].compactMap({ $0 }) {
            let key = candidate.lowercased()
            if seen.insert(key).inserted {
                parts.append(candidate)
            }
        }
        if !parts.isEmpty {
            return truncate(parts.prefix(2).joined(separator: ", "), limit: 40)
        }

        if let point = findings.first(where: { $0.kind == .location })?.coordinate {
            return formatCoordinate(point)
        }
        return nil
    }

    private static func formatCoordinate(_ point: GeoPoint) -> String {
        let latDir = point.latitude >= 0 ? "N" : "S"
        let lonDir = point.longitude >= 0 ? "E" : "W"
        return String(format: "%.2f°%@ %.2f°%@", abs(point.latitude), latDir, abs(point.longitude), lonDir)
    }

    // MARK: - Capture / Creation Date

    private static func extractCaptureDate(from fields: [Field]) -> String? {
        for tag in dateTagPriority {
            guard let raw = firstValue(named: [tag], in: fields) else { continue }
            if let day = extractISODay(raw) {
                return day
            }
        }
        return nil
    }

    private static func extractISODay(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("D:") {
            text = String(text.dropFirst(2))
            if text.count >= 8 {
                let y = text.prefix(4)
                let m = text.dropFirst(4).prefix(2)
                let d = text.dropFirst(6).prefix(2)
                if y.allSatisfy(\.isNumber), m.allSatisfy(\.isNumber), d.allSatisfy(\.isNumber), y != "0000" {
                    return "\(y)-\(m)-\(d)"
                }
            }
            return nil
        }
        guard text.count >= 10 else { return nil }
        let bytes = Array(text.utf8)
        let isDigit: (UInt8) -> Bool = { $0 >= 0x30 && $0 <= 0x39 }
        guard bytes.prefix(4).allSatisfy(isDigit),
              (bytes[4] == 0x2D || bytes[4] == 0x3A),
              isDigit(bytes[5]), isDigit(bytes[6]),
              (bytes[7] == 0x2D || bytes[7] == 0x3A),
              isDigit(bytes[8]), isDigit(bytes[9]) else { return nil }
        let y = String(text.prefix(4))
        guard y != "0000" else { return nil }
        let m = String(text.dropFirst(5).prefix(2))
        let d = String(text.dropFirst(8).prefix(2))
        return "\(y)-\(m)-\(d)"
    }

    // MARK: - Utilities

    private static func firstValue(named names: [String], in fields: [Field]) -> String? {
        for name in names {
            if let match = fields.first(where: { $0.id.name == name }) {
                let cleaned = cleanScalar(match.value)
                if !cleaned.isEmpty { return cleaned }
            }
        }
        return nil
    }

    private static func splitValues(_ raw: String) -> [String] {
        raw.components(separatedBy: ", ").flatMap { part in
            part.split(whereSeparator: \.isNewline).map(String.init)
        }
    }

    private static func cleanScalar(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }
}
