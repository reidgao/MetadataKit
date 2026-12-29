import Foundation

/// Finds the parts of a workbook or presentation that hold nothing but comments, the people in them, speaker notes, or
/// a record of who edited it.
enum OfficeReviewPart {
    private struct Root: Hashable {
        let namespace: String
        let name: String
    }

    private static let links: Set<String> = {
        let office = ["comments", "commentAuthors", "notesSlide", "revisionHeaders", "revisionLog", "usernames"].flatMap { [
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/" + $0,
            "http://purl.oclc.org/ooxml/officeDocument/relationships/" + $0,
        ] }
        let microsoft = [
            "2016/11/relationships/changesInfo", "2017/10/relationships/threadedComment", "2017/10/relationships/person",
            "2018/10/relationships/comments", "2018/10/relationships/authors", "2019/05/relationships/documenttasks",
        ].map { "http://schemas.microsoft.com/office/" + $0 }
        return Set(office + microsoft)
    }()

    private static let types: Set<String> = [
        "application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml",
        "application/vnd.openxmlformats-officedocument.presentationml.comments+xml",
        "application/vnd.openxmlformats-officedocument.presentationml.commentAuthors+xml",
        "application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml",
        "application/vnd.ms-excel.threadedcomments+xml", "application/vnd.ms-excel.person+xml",
        "application/vnd.ms-powerpoint.comments+xml", "application/vnd.ms-powerpoint.authors+xml",
        "application/vnd.ms-office.documenttasks+xml",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.revisionHeaders+xml",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.revisionLog+xml",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.userNames+xml",
        "application/vnd.ms-powerpoint.changesinfo+xml",
    ]

    private static let roots: Set<Root> = {
        let byNamespace = [
            "http://schemas.openxmlformats.org/spreadsheetml/2006/main": ["comments", "headers", "revisions", "users"],
            "http://purl.oclc.org/ooxml/spreadsheetml/main": ["comments", "headers", "revisions", "users"],
            "http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments": ["ThreadedComments", "personList"],
            "http://schemas.openxmlformats.org/presentationml/2006/main": ["cmLst", "cmAuthorLst", "notes"],
            "http://purl.oclc.org/ooxml/presentationml/main": ["cmLst", "cmAuthorLst", "notes"],
            "http://schemas.microsoft.com/office/powerpoint/2018/8/main": ["cmLst", "authorLst"],
            "http://schemas.microsoft.com/office/tasks/2019/documenttasks": ["Tasks"],
            "http://schemas.microsoft.com/office/powerpoint/2013/main/command": ["chgInfo"],
        ]
        return Set(byNamespace.flatMap { namespace, names in names.map { Root(namespace: namespace, name: $0) } })
    }()

    /// Each of these parts with its contents. One that says it is of this kind but can't be made sense of is an error:
    /// passing over it would report a file as clean that isn't.
    static func find(in package: OfficePackage) throws -> [String: OfficeElement] {
        let linked = Set(package.links.values.joined().filter { links.contains($0.type) }.compactMap(\.target))
        var found: [String: OfficeElement] = [:]
        for part in package.parts {
            try Task.checkCancellation()
            let type = package.type(of: part)
            if linked.contains(part) || type.map(types.contains) == true {
                let element = try package.read(part)
                guard isKnown(element) else { throw MetadataError.unsupportedStructure(detail: "Unrecognised comment or record part") }
                found[part] = element
            } else if isUnnamed(type, part) {
                // Some programs drop the link and the listing but leave the part itself in the file.
                let bytes = try package.bytes(part)
                if let root = try? OfficeElement.root(of: bytes), isKnown(root) { found[part] = try OfficeElement.parse(bytes) }
            }
        }
        return found
    }

    private static func isKnown(_ element: OfficeElement) -> Bool { roots.contains(Root(namespace: element.namespace, name: element.name)) }

    /// Whether the file doesn't say what the XML in the part is for. The types that do name their vendor.
    private static func isUnnamed(_ type: String?, _ part: String) -> Bool {
        (part as NSString).pathExtension.lowercased() == "xml" && type?.lowercased().contains("/vnd.") != true
    }
}
