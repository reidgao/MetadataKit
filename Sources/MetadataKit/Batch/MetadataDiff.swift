import Foundation

/// Side-by-side comparison row between two files' metadata fields.
public struct FieldDiffRow: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case changed
        case onlyLeft
        case onlyRight
        case same
    }

    public let id: FieldID
    public let group: String
    public let name: String
    public let leftValue: String?
    public let rightValue: String?
    public let kind: Kind

    public init(id: FieldID, leftValue: String?, rightValue: String?, kind: Kind) {
        self.id = id
        self.group = id.group
        self.name = id.name
        self.leftValue = leftValue
        self.rightValue = rightValue
        self.kind = kind
    }
}

/// Deterministic two-file metadata diff engine for auditing edits, comparing camera outputs,
/// or verifying pre- and post-sanitization copies.
public enum MetadataDiff {
    public struct Summary: Equatable, Sendable {
        public let rows: [FieldDiffRow]
        public let changedCount: Int
        public let onlyLeftCount: Int
        public let onlyRightCount: Int
        public let sameCount: Int

        public var differenceCount: Int { changedCount + onlyLeftCount + onlyRightCount }
    }

    public static func compare(left: [FieldSection], right: [FieldSection]) -> Summary {
        var order: [FieldID] = []
        var leftMap: [FieldID: String] = [:]
        var rightMap: [FieldID: String] = [:]

        for section in left {
            for field in section.fields where !field.value.isEmpty {
                if leftMap[field.id] == nil { order.append(field.id) }
                leftMap[field.id] = field.value
            }
        }
        for section in right {
            for field in section.fields where !field.value.isEmpty {
                if leftMap[field.id] == nil && rightMap[field.id] == nil { order.append(field.id) }
                rightMap[field.id] = field.value
            }
        }

        var rows: [FieldDiffRow] = []
        var changed = 0, onlyLeft = 0, onlyRight = 0, same = 0

        for id in order {
            let l = leftMap[id]
            let r = rightMap[id]
            let kind: FieldDiffRow.Kind
            switch (l, r) {
            case (let lv?, let rv?) where lv == rv:
                kind = .same
                same += 1
            case (_?, _?):
                kind = .changed
                changed += 1
            case (_?, nil):
                kind = .onlyLeft
                onlyLeft += 1
            case (nil, _?):
                kind = .onlyRight
                onlyRight += 1
            case (nil, nil):
                continue
            }
            rows.append(FieldDiffRow(id: id, leftValue: l, rightValue: r, kind: kind))
        }

        return Summary(
            rows: rows,
            changedCount: changed,
            onlyLeftCount: onlyLeft,
            onlyRightCount: onlyRight,
            sameCount: same
        )
    }
}
