import Foundation

/// Signed time offset used to shift capture, document, and file system timestamps in batch.
public struct TimeShiftOffset: Equatable, Sendable {
    public var seconds: TimeInterval

    public init(seconds: TimeInterval) {
        self.seconds = seconds
    }

    public init(days: Int = 0, hours: Int = 0, minutes: Int = 0, seconds: Int = 0) {
        self.seconds = TimeInterval(days) * 86_400 + TimeInterval(hours) * 3_600 + TimeInterval(minutes) * 60 + TimeInterval(seconds)
    }

    /// An offset beyond the supported calendar span cannot produce any valid shifted date.
    public var isValid: Bool { seconds.isFinite && abs(seconds) <= 301 * 366 * 86_400 }

    public var isZero: Bool { seconds == 0 }

    /// Human-readable offset string such as `+2h 30m` or `-1d 4h`.
    public var formatted: String {
        guard isValid else { return "—" }
        if isZero { return "0s" }
        let sign = seconds >= 0 ? "+" : "−"
        var rem = Int(abs(seconds).rounded())
        let d = rem / 86_400; rem %= 86_400
        let h = rem / 3_600; rem %= 3_600
        let m = rem / 60; rem %= 60
        let s = rem
        var parts: [String] = []
        if d > 0 { parts.append("\(d)d") }
        if h > 0 { parts.append("\(h)h") }
        if m > 0 { parts.append("\(m)m") }
        if s > 0 || parts.isEmpty { parts.append("\(s)s") }
        return sign + parts.joined(separator: " ")
    }
}

/// Pure, deterministic timestamp shifter supporting EXIF (`YYYY:MM:DD HH:MM:SS`), ISO-8601
/// (`YYYY-MM-DDTHH:MM:SSZ`), PDF (`D:YYYYMMDDHHmmSS`), and file system timestamps.
public enum MetadataTimeShift {
    private static let exifRegex = try? NSRegularExpression(
        pattern: #"^(\d{4}):(\d{2}):(\d{2})[ T](\d{2}):(\d{2}):(\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})?$"#
    )
    private static let isoRegex = try? NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})([ T])(\d{2}):(\d{2}):(\d{2})(\.\d+)?(Z|[+-]\d{2}:?\d{2})?$"#
    )
    private static let pdfRegex = try? NSRegularExpression(
        pattern: #"^D:(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(.*)$"#
    )

    /// Shifts a single formatted timestamp string by `offset`, preserving its exact original syntax,
    /// fractional seconds, and timezone suffix. Returns `nil` if the value is not a recognized date
    /// or is an all-zero placeholder (`0000:00:00 00:00:00`).
    public static func shift(_ value: String, by offset: TimeShiftOffset) -> String? {
        guard offset.isValid, !offset.isZero else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("0000") else { return nil }

        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)

        if let m = exifRegex?.firstMatch(in: trimmed, range: range),
           let shifted = shiftComponents(
               year: Int(ns.substring(with: m.range(at: 1))),
               month: Int(ns.substring(with: m.range(at: 2))),
               day: Int(ns.substring(with: m.range(at: 3))),
               hour: Int(ns.substring(with: m.range(at: 4))),
               minute: Int(ns.substring(with: m.range(at: 5))),
               second: Int(ns.substring(with: m.range(at: 6))),
               by: offset.seconds
           ) {
            let frac = m.range(at: 7).location != NSNotFound ? ns.substring(with: m.range(at: 7)) : ""
            let tz = m.range(at: 8).location != NSNotFound ? ns.substring(with: m.range(at: 8)) : ""
            return String(
                format: "%04d:%02d:%02d %02d:%02d:%02d%@%@",
                shifted.year, shifted.month, shifted.day, shifted.hour, shifted.minute, shifted.second, frac, tz
            )
        }

        if let m = isoRegex?.firstMatch(in: trimmed, range: range),
           let shifted = shiftComponents(
               year: Int(ns.substring(with: m.range(at: 1))),
               month: Int(ns.substring(with: m.range(at: 2))),
               day: Int(ns.substring(with: m.range(at: 3))),
               hour: Int(ns.substring(with: m.range(at: 5))),
               minute: Int(ns.substring(with: m.range(at: 6))),
               second: Int(ns.substring(with: m.range(at: 7))),
               by: offset.seconds
           ) {
            let sep = ns.substring(with: m.range(at: 4))
            let frac = m.range(at: 8).location != NSNotFound ? ns.substring(with: m.range(at: 8)) : ""
            let tz = m.range(at: 9).location != NSNotFound ? ns.substring(with: m.range(at: 9)) : ""
            return String(
                format: "%04d-%02d-%02d%@%02d:%02d:%02d%@%@",
                shifted.year, shifted.month, shifted.day, sep, shifted.hour, shifted.minute, shifted.second, frac, tz
            )
        }

        if let m = pdfRegex?.firstMatch(in: trimmed, range: range),
           let shifted = shiftComponents(
               year: Int(ns.substring(with: m.range(at: 1))),
               month: Int(ns.substring(with: m.range(at: 2))),
               day: Int(ns.substring(with: m.range(at: 3))),
               hour: Int(ns.substring(with: m.range(at: 4))),
               minute: Int(ns.substring(with: m.range(at: 5))),
               second: Int(ns.substring(with: m.range(at: 6))),
               by: offset.seconds
           ) {
            let tail = ns.substring(with: m.range(at: 7))
            return String(
                format: "D:%04d%02d%02d%02d%02d%02d%@",
                shifted.year, shifted.month, shifted.day, shifted.hour, shifted.minute, shifted.second, tail
            )
        }

        return nil
    }

    /// Plans shifting every editable date field in `sections` by `offset`.
    public static func plan(
        url: URL,
        sections: [FieldSection],
        offset: TimeShiftOffset,
        includeFileDates: Bool = true
    ) -> BatchFilePlan {
        guard offset.isValid, !offset.isZero else {
            return BatchFilePlan(url: url, changes: Changes(), editCount: 0, removalCount: 0, additionCount: 0, removesHistory: false)
        }

        var edits: [FieldID: String] = [:]
        for section in sections {
            if !includeFileDates && section.title == FileAttributes.systemGroup { continue }
            for field in section.fields where field.isEditable && field.kind == .date {
                if let updated = shift(field.value, by: offset), updated != field.value {
                    edits[field.id] = updated
                }
            }
        }
        return BatchFilePlan(
            url: url,
            changes: Changes(edits: edits),
            editCount: edits.count,
            removalCount: 0,
            additionCount: 0,
            removesHistory: false
        )
    }

    private struct DateParts {
        let year, month, day, hour, minute, second: Int
    }

    private static func shiftComponents(
        year: Int?, month: Int?, day: Int?, hour: Int?, minute: Int?, second: Int?,
        by seconds: TimeInterval
    ) -> DateParts? {
        guard let y = year, let mo = month, let d = day, let h = hour, let mi = minute, let s = second,
              (1900...2200).contains(y), (1...12).contains(mo), (1...31).contains(d),
              (0...23).contains(h), (0...59).contains(mi), (0...59).contains(s) else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d
        comps.hour = h; comps.minute = mi; comps.second = s
        guard comps.isValidDate(in: cal), let base = cal.date(from: comps) else { return nil }
        let shifted = base.addingTimeInterval(seconds)
        let out = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: shifted)
        guard let oy = out.year, (1900...2200).contains(oy), let omo = out.month, let od = out.day,
              let oh = out.hour, let omi = out.minute, let os = out.second else { return nil }
        return DateParts(year: oy, month: omo, day: od, hour: oh, minute: omi, second: os)
    }
}
