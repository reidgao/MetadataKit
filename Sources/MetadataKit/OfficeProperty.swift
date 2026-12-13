import Foundation

enum OfficeSection {
    static let summary = "Summary"
    static let document = "Document"
    static let custom = "Custom"
}

struct OfficeEntry {
    var section: String
    var name: String
    var value: String
    var editable: Bool
    var deletable: Bool
}

/// One requested change. A nil value deletes the property; an empty group means "decide from the name".
struct OfficeChange {
    var group: String
    var name: String
    var value: String?
}

enum OfficeNames {
    /// Always listed, even when the document does not contain them yet.
    static let summary = ["Title", "Subject", "Author", "Keywords", "Comments", "Category", "LastModifiedBy", "CreateDate", "ModifyDate"]
    static let document = ["Manager", "Company", "TotalEditTime"]

    /// Standard fields first (listed even when empty), then everything else in file order, then custom ones.
    static func arrange(_ entries: [OfficeEntry]) -> [OfficeEntry] {
        func ordered(_ section: String, _ names: [String]) -> [OfficeEntry] {
            let own = entries.filter { $0.section == section }
            let head = names.map { n in
                own.first { $0.name == n } ?? OfficeEntry(section: section, name: n, value: "", editable: true, deletable: false)
            }
            return head + own.filter { !names.contains($0.name) }
        }
        return ordered(OfficeSection.summary, summary) + ordered(OfficeSection.document, document)
            + entries.filter { $0.section == OfficeSection.custom }
    }
}

public enum DateText {
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    public static func display(_ date: Date, in zone: TimeZone = .current) -> String {
        let f = formatter("yyyy-MM-dd HH:mm:ss")
        f.timeZone = zone
        return f.string(from: date)
    }

    /// The time zone a date string's suffix names ("Z", "-04:00"), if it has one.
    public static func zone(of text: String) -> TimeZone? {
        let suffix = zoneSuffix(text)
        if suffix.isEmpty { return nil }
        if suffix == "Z" { return TimeZone(secondsFromGMT: 0) }
        let digits = suffix.dropFirst().replacingOccurrences(of: ":", with: "")
        guard digits.count == 4, let h = Int(digits.prefix(2)), let m = Int(digits.suffix(2)) else { return nil }
        return TimeZone(secondsFromGMT: (suffix.hasPrefix("-") ? -1 : 1) * (h * 3600 + m * 60))
    }

    public static func parse(_ text: String) -> Date? {
        let t = text.trimmingCharacters(in: .whitespaces)
        for format in [
            "yyyy-MM-dd HH:mm:ssXXXXX", "yyyy-MM-dd HH:mm:ss.SSSXXXXX", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
            "yyyy:MM:dd HH:mm:ssXXXXX", "yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd", "yyyy:MM:dd",
        ] {
            if let d = formatter(format).date(from: t) { return d }
        }
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            let f = ISO8601DateFormatter()
            f.formatOptions = options
            if let d = f.date(from: t) { return d }
        }
        return nil
    }

    private static let zoneSuffixRegex = try? NSRegularExpression(pattern: "(Z|[+-]\\d{2}:?\\d{2})$")

    /// The trailing time zone of a date string ("Z", "+08:00"), if any.
    public static func zoneSuffix(_ text: String) -> String {
        let ns = text as NSString
        guard let m = zoneSuffixRegex?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)), text.count > 16 else { return "" }
        return ns.substring(with: m.range)
    }

    static func w3cdtf(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}

enum OfficeKind {
    case ooxml
    case legacy

    init?(pathExtension ext: String) {
        switch ext.lowercased() {
        case "docx", "docm", "dotx", "dotm", "pptx", "pptm", "potx", "potm", "ppsx", "ppsm", "xlsx", "xlsm", "xltx", "xltm":
            self = .ooxml
        case "doc", "dot", "ppt", "pps", "pot", "xls", "xlt":
            self = .legacy
        default:
            return nil
        }
    }
}
