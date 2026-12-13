import Foundation

/// A specific thing a field gives away, with the exact text it was found in.
public struct Detail: Identifiable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        /// An e-mail address.
        case email
        /// A phone number.
        case phone
        /// A web address; `reveals` is its host.
        case web
        /// A file path naming an account on a computer; `reveals` is the account name.
        case account
        /// A path on a network server; `reveals` is the server's name.
        case server
        /// A GPS position; `reveals` is how precise it is, in metres.
        case location
        /// The operating system and its version.
        case system
        /// Someone other than the author saved it last; `reveals` is the author, the field holds the last editor.
        case editor
    }

    public let kind: Kind
    /// The field it was found in.
    public let field: Field
    /// The text in the field that gives it away.
    public let match: String
    /// What it gives away (see `Kind`).
    public let reveals: String
    public var id: String { "\(kind.rawValue)|\(field.id.group)|\(field.id.name)|\(match)" }
}

/// Finds specific details in field values by fixed patterns, so they can be shown exactly as they are.
public enum Details {
    public static func find(in sections: [FieldSection]) -> [Detail] {
        let fields = sections.flatMap(\.fields).filter { !$0.value.isEmpty && $0.kind != .binary }
        var details: [Detail] = []
        var seen = Set<String>()
        func add(_ kind: Detail.Kind, _ field: Field, _ match: String, _ reveals: String) {
            // The same address in several fields is one detail, shown where it first appears.
            guard seen.insert("\(kind.rawValue)|\(reveals.lowercased())").inserted else { return }
            details.append(Detail(kind: kind, field: field, match: match, reveals: reveals))
        }
        for field in fields {
            let value = field.value
            for m in matches(email, in: value) { add(.email, field, m.text, m.text) }
            if mayHoldPhoneNumbers(field) {
                for m in matches(phone, in: value) where isPhone(m.text, in: field) { add(.phone, field, m.text, m.text) }
            }
            for m in matches(web, in: value) {
                if let host = URL(string: m.text)?.host() { add(.web, field, m.text, host) }
            }
            for pattern in accountPaths {
                for m in matches(pattern, in: value) {
                    if let name = m.groups.first, !sharedAccounts.contains(name.lowercased()) { add(.account, field, m.text, name) }
                }
            }
            for pattern in serverPaths {
                for m in matches(pattern, in: value) { if let host = m.groups.first { add(.server, field, m.text, host) } }
            }
            if Findings.kind(of: field.id) == .software {
                for m in matches(system, in: value) { add(.system, field, m.text, m.text) }
            }
        }
        if let position = fields.first(where: { ["GPSPosition", "GPSCoordinates"].contains($0.id.name) }),
           let metres = precision(of: position.value) {
            add(.location, position, position.value, String(format: "%.2g", metres))
        }
        // A PDF's Creator is the app that made it, not a person.
        let author = fields.first { $0.id.name == "Author" || (["Creator", "Artist"].contains($0.id.name) && $0.id.group != "PDF") }
        if let author, let editor = fields.first(where: { $0.id.name == "LastModifiedBy" }),
           normalized(editor.value) != normalized(author.value), !normalized(author.value).contains(normalized(editor.value)) {
            add(.editor, editor, editor.value, author.value)
        }
        return details
    }

    /// How precise a position is, in metres, from the number of decimals it was written with.
    static func precision(of text: String) -> Double? {
        let first = text.split(separator: ",").first.map(String.init) ?? text
        func decimals(after marker: Character?) -> Int {
            let part = marker.flatMap { m in first.split(separator: m, maxSplits: 1).first.map(String.init) } ?? first
            guard let number = part.split(whereSeparator: { !$0.isNumber && $0 != "." }).last else { return 0 }
            return number.split(separator: ".").dropFirst().first?.count ?? 0
        }
        if first.contains("\"") { return 30.87 * pow(10, -Double(decimals(after: "\""))) }
        if first.contains("'") { return 1852 * pow(10, -Double(decimals(after: "'"))) }
        guard Double(first.trimmingCharacters(in: .whitespaces)) != nil else { return nil }
        return 111_320 * pow(10, -Double(decimals(after: nil)))
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// Phone numbers are typed by people, into text: not into colour profiles, camera internals, calculated
    /// values or file-system data, whose lists of numbers only look like phone numbers.
    private static func mayHoldPhoneNumbers(_ field: Field) -> Bool {
        guard field.kind == .text, !technicalGroups.contains(where: field.id.group.hasPrefix),
              !FieldCatalog.isMakerNotes(field.id.group) else { return false }
        return phoneNamed(field) || !["Date", "Time", "Size", "Count", "Length", "Number", "Version", "Offset", "ID"]
            .contains { field.id.name.contains($0) }
    }

    private static let technicalGroups = ["ICC", "Composite", "File", "System", "JUMBF", "MPF", "MPImage", "Photoshop",
                                          "APP", "JFIF", "Adobe", "Ducky", "CanonVRD", "XMP-crs", "XMP-tiff", "XMP-exif"]

    /// The field's own name says it holds a phone number.
    private static func phoneNamed(_ field: Field) -> Bool {
        let name = (field.id.name + " " + field.label).lowercased()
        return ["phone", "tel", "fax", "mobile", "cell", "contact", "电话", "手机", "電話"].contains { name.contains($0) }
    }

    /// 8 to 15 digits in groups, written the way people write phone numbers. A value that is nothing but
    /// numbers ("255 0 255 0") counts only with a leading "+" or in a field named for phone numbers.
    private static func isPhone(_ text: String, in field: Field) -> Bool {
        let digits = text.filter(\.isNumber).count
        guard (8...15).contains(digits) else { return false }
        if text.range(of: "^\\d{4}-\\d{1,2}-\\d{1,2}", options: .regularExpression) != nil { return false }
        let onlyNumbers = field.value.allSatisfy { $0.isNumber || " +-()".contains($0) }
        return !onlyNumbers || text.hasPrefix("+") || phoneNamed(field)
    }

    private static let email = try? NSRegularExpression(pattern: "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}", options: .caseInsensitive)
    /// Digit groups separated by spaces or hyphens, optionally with a "+country" and an "(area)"; never inside an
    /// identifier or a decimal number.
    private static let phone = try? NSRegularExpression(
        pattern: "(?<![\\w.\\-/])(?:\\+\\d{1,3}[ \\-]?)?(?:\\(\\d{1,4}\\)[ \\-]?)?\\d{2,4}(?:[ \\-]\\d{2,4}){1,4}(?![\\w.\\-/])")
    private static let web = try? NSRegularExpression(pattern: "(?:https?|ftp)://[^\\s\"'<>]+", options: .caseInsensitive)
    private static let accountPaths = [
        "/Users/([^/\\s]+)/", "/home/([^/\\s]+)/", "[A-Za-z]:\\\\Users\\\\([^\\\\]+)\\\\", "[A-Za-z]:\\\\Documents and Settings\\\\([^\\\\]+)\\\\",
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let serverPaths = ["\\\\\\\\([A-Za-z0-9._-]+)\\\\", "(?:smb|afp|nfs)://([A-Za-z0-9._-]+)"]
        .compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let system = try? NSRegularExpression(
        pattern: "(?:Mac OS X|macOS|OS X|iOS|iPadOS|Windows(?: NT)?|Android|Linux)(?: Version)? ?[0-9][0-9._]*(?: \\(Build [^)]+\\))?")
    /// Folders every computer has; they name no one.
    private static let sharedAccounts: Set<String> = ["shared", "public", "default", "all users", "guest", "administrator"]

    private static func matches(_ regex: NSRegularExpression?, in text: String) -> [(text: String, groups: [String])] {
        guard let regex else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            let groups = (1..<max(m.numberOfRanges, 1)).compactMap { i in
                m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i))
            }
            return (ns.substring(with: m.range).trimmingCharacters(in: .whitespaces), groups)
        }
    }
}
