import Foundation

/// The dated events in a file's metadata, oldest first, built from the fields alone.
public struct TimelineEvent: Identifiable, Hashable, Sendable {
    public let date: Date
    /// The value as the file records it, with its own time zone if it has one.
    public let text: String
    /// Every field that records this moment.
    public let fields: [Field]
    public var id: String { text + fields.map(\.id.name).joined() }
}

public enum Timeline {
    /// Fields that record the same moment, to the second, become one event.
    public static func events(in sections: [FieldSection]) -> [TimelineEvent] {
        let dated = Topic.history.fields(in: sections).filter { $0.kind == .date }.compactMap { field in
            DateText.parse(field.value).map { (field, $0) }
        }
        var events: [TimelineEvent] = []
        for (field, date) in dated {
            if let last = events.last, abs(last.date.timeIntervalSince(date)) < 1 {
                events[events.count - 1] = TimelineEvent(date: last.date, text: last.text, fields: last.fields + [field])
            } else {
                events.append(TimelineEvent(date: date, text: field.value, fields: [field]))
            }
        }
        return events
    }
}
