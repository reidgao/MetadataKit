import Foundation

/// Takes comments, the people in them, speaker notes and records of who edited the file out of a workbook or
/// presentation, together with every link and listing that mentions them and whatever only they used. The rest of the
/// file keeps its bytes. What is hidden stays: a formula or a link may depend on it.
enum OfficeCleaner {
    private typealias Links = [String: [OfficePackage.Link]]

    /// A part that stays, without some of what was in it, and the links only that used.
    private typealias Trimmed = (bytes: [UInt8], unused: Set<String>)

    static func clean(_ bytes: [UInt8]) throws -> [UInt8] {
        let review = try OfficeReview(bytes: bytes)
        guard !review.changes.isEmpty else { return bytes }
        let package = review.package
        guard !package.isSigned else { throw MetadataError.signedOffice }
        let trimmed = try review.drawings.mapValues { try $0.withoutBoxes() }.merging(withoutPersonalViews(review)) { first, _ in first }
        let links = package.links.reduce(into: Links()) { links, item in
            let dead = trimmed[item.key]?.unused ?? []
            links[item.key] = item.value.filter { link in !dead.contains(link.id) && link.target.map(review.parts.contains) != true }
        }
        let removed = review.parts.union(abandoned(in: package, by: links, without: review.parts))
        let kept = links.filter { !removed.contains($0.key) }

        var edits = trimmed.mapValues(\.bytes)
        for (part, remaining) in kept where remaining.count != package.links[part]?.count {
            try Task.checkCancellation()
            let cut = Set((package.links[part] ?? []).map(\.id)).subtracting(remaining.map(\.id))
            if part != OfficePackage.root, let edited = try withoutMentions(of: cut, in: edits[part] ?? package.bytes(part)) {
                edits[part] = edited
            }
            guard let entry = package.linksEntry(of: part) else { throw MetadataError.malformed(detail: "Missing Office links") }
            edits[entry] = try OfficeElement.cutting(package.bytes(entry)) { $0.name == "Relationship" && cut.contains($0.attributes["Id"] ?? "") }
        }
        edits[package.listing] = try OfficeElement.cutting(package.bytes(package.listing)) {
            $0.name == "Override" && $0.attributes["PartName"].flatMap(package.part(listedAs:)).map(removed.contains) == true
        }
        let result = try package.zip.patched(edits, removing: removed.union(removed.compactMap(package.linksEntry)))

        let after = try OfficeReview(bytes: result)
        guard after.parts.isEmpty, after.drawings.isEmpty, after.changes.isEmpty, try after.hidden() == review.hidden(),
              after.package.links == kept else {
            throw MetadataError.historyWouldChangeContent
        }
        return result
    }

    /// What only the links that go led to, such as a picture on a notes page. Parts that nothing led to in the first
    /// place are none of this cleaning's business, and neither is what they use.
    private static func abandoned(in package: OfficePackage, by links: Links, without removed: Set<String>) -> Set<String> {
        // Notes also point back to their slide, but it isn't something they use.
        let uses = package.links.mapValues { $0.filter { !$0.type.hasSuffix("/slide") } }
        let lost = uses.flatMap { part, all in
            removed.contains(part) ? all : Array(Set(all).subtracting(links[part] ?? []))
        }.compactMap(\.target)
        let before = OfficePackage.reachable(from: [OfficePackage.root], by: package.links)
            .union(lost).union(OfficePackage.reachable(from: lost, by: uses))
        let loose = Set(package.parts).subtracting(before).subtracting(removed)
        return before.subtracting(OfficePackage.reachable(from: [OfficePackage.root] + loose, by: links))
    }

    // MARK: Slides

    private static let modernComments = "http://schemas.microsoft.com/office/powerpoint/2018/8/main"

    /// A slide points to its modern comments from within as well. Nil when the part doesn't mention any of `links`.
    private static func withoutMentions(of links: Set<String>, in bytes: [UInt8]) throws -> [UInt8]? {
        guard OfficeElement.mayContain(links.flatMap { ["\"\($0)\"", "'\($0)'"] }, in: bytes) else { return nil }
        let cut = try OfficeElement.cutting(bytes, where: isCommentMark)
        // PowerPoint and Excel call a file damaged when a link in use isn't there.
        guard try OfficeElement.parse(cut).all.allSatisfy({ links.isDisjoint(with: $0.references) }) else {
            throw MetadataError.unsupportedStructure(detail: "Unrecognised use of comments")
        }
        return cut == bytes ? nil : cut
    }

    private static func isCommentMark(_ element: OfficeElement) -> Bool {
        if element.name == "ext" { return element.children.contains { $0.name == "commentRel" && $0.namespace == modernComments } }
        return element.name == "extLst" && !element.children.isEmpty && element.children.allSatisfy(isCommentMark)
    }

    // MARK: Personal views

    /// A shared workbook has a view for each person who opened it, named after them, and each sheet has settings for
    /// each view. Excel refuses a file in which only the view itself is gone.
    private static func withoutPersonalViews(_ review: OfficeReview) throws -> [String: Trimmed] {
        guard !review.personalViews.isEmpty else { return [:] }
        let ids = Set(review.personalViews.compactMap { $0.attributes["guid"]?.lowercased() })
        func isPersonal(_ element: OfficeElement) -> Bool {
            switch element.name {
            case "customWorkbookView": element.attributes.isOn("personalView")
            case "customSheetView": element.attributes["guid"].map { ids.contains($0.lowercased()) } == true
            case "customWorkbookViews", "customSheetViews": !element.children.isEmpty && element.children.allSatisfy(isPersonal)
            default: false
            }
        }
        let workbook = [review.package.main: try trimming(review.package.bytes(review.package.main), where: isPersonal)]
        return try Set(review.pages.compactMap(\.part)).reduce(into: workbook.compactMapValues { $0 }) { trimmed, sheet in
            try Task.checkCancellation()
            trimmed[sheet] = try trimmingAroundRows(review.package.sheetBytes(sheet), where: isPersonal)
        }
    }

    /// The rows of a sheet can take gigabytes once they are read as elements. There are no views in them, so they are
    /// set aside meanwhile.
    private static func trimmingAroundRows(_ sheet: [UInt8], where isRemoved: (OfficeElement) -> Bool) throws -> Trimmed? {
        let data = Data(sheet)
        guard let start = data.range(of: Data("<sheetData>".utf8))?.upperBound,
              let end = data.range(of: Data("</sheetData>".utf8), options: .backwards)?.lowerBound, start <= end else {
            return try trimming(sheet, where: isRemoved)
        }
        guard let rest = try trimming(Array(sheet[..<start] + sheet[end...]), where: isRemoved) else { return nil }
        guard rest.bytes.starts(with: sheet[..<start]) else { throw MetadataError.unsupportedStructure(detail: "Office sheet") }
        return (Array(sheet[..<end] + rest.bytes[start...]), rest.unused)
    }

    // MARK: Trimming

    /// Nil when there is nothing to remove. Elements take far more memory than the bytes they are read from, so a sheet that
    /// is too large even without its rows is refused.
    private static func trimming(_ bytes: [UInt8], where isRemoved: (OfficeElement) -> Bool) throws -> Trimmed? {
        guard bytes.count <= ZipArchive.maxEntrySize else { throw MetadataError.tooLarge(detail: "Office sheet") }
        let cut = try OfficeElement.cutting(bytes, where: isRemoved)
        return cut == bytes ? nil : (cut, try references(bytes).subtracting(references(cut)))
    }

    private static func references(_ bytes: [UInt8]) throws -> Set<String> {
        Set(try OfficeElement.parse(bytes).all.flatMap(\.references))
    }
}
