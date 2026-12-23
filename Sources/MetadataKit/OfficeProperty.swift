import Foundation
import Synchronization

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
    /// Making a formatter takes far longer than using one, and reading a folder handles several dates per file.
    private struct Formatters: Sendable {
        let zone: TimeZone
        let display: DateFormatter
        let inputs: [DateFormatter]

        init(zone: TimeZone) {
            self.zone = zone
            display = DateText.formatter("yyyy-MM-dd HH:mm:ss", in: zone)
            inputs = [
                "yyyy-MM-dd HH:mm:ssXXXXX", "yyyy-MM-dd HH:mm:ss.SSSXXXXX", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
                "yyyy:MM:dd HH:mm:ssXXXXX", "yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd", "yyyy:MM:dd",
            ].map { DateText.formatter($0, in: zone) }
        }
    }

    private static let shared = Mutex(Formatters(zone: .current))

    /// The formatters for the Mac's time zone, made anew when it changes.
    private static var formatters: Formatters {
        let zone = TimeZone.current
        return shared.withLock { formatters in
            if formatters.zone != zone { formatters = Formatters(zone: zone) }
            return formatters
        }
    }

    /// `ISO8601DateFormatter` is not declared safe to share between threads.
    private static let internetFormatters = Mutex(
        [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]].map { (options: ISO8601DateFormatter.Options) in
            let f = ISO8601DateFormatter()
            f.formatOptions = options
            return f
        })

    private static func formatter(_ format: String, in zone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        f.timeZone = zone
        return f
    }

    public static func display(_ date: Date) -> String {
        formatters.display.string(from: date)
    }

    public static func display(_ date: Date, in zone: TimeZone) -> String {
        formatter("yyyy-MM-dd HH:mm:ss", in: zone).string(from: date)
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
        for f in formatters.inputs {
            if let d = f.date(from: t) { return d }
        }
        return internetFormatters.withLock { $0.lazy.compactMap { $0.date(from: t) }.first }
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
