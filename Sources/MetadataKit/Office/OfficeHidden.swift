import Foundation

/// What is in a workbook or presentation but isn't shown. Cleaning keeps all of it, since a formula or a link may
/// depend on it.
extension OfficeReview {
    /// Reading every sheet takes too long for a folder with thousands of files, so this is only done when asked for.
    func hidden() throws -> [HiddenItem] {
        isWorkbook ? hiddenSheets + (try hiddenCells()) + hiddenNames : try hiddenSlides()
    }

    /// What `look` finds in the part of each sheet or slide, in their order. A small file can list the same one
    /// thousands of times, so each is read only once.
    private func onEachPage<Found>(_ look: (String) throws -> Found) throws -> [Found] {
        var known: [String: Found] = [:]
        return try pages.map { page in
            try Task.checkCancellation()
            guard let part = page.part else { throw MetadataError.malformed(detail: "Missing sheet or slide") }
            if let found = known[part] { return found }
            let found = try look(part)
            known[part] = found
            return found
        }
    }

    // MARK: Workbooks

    private var hiddenSheets: [HiddenItem] {
        pages.enumerated().compactMap { index, sheet in
            let state = sheet.item.attributes["state"] ?? "visible"
            guard state != "visible" else { return nil }
            return HiddenItem(kind: state == "veryHidden" ? .veryHiddenSheet : .hiddenSheet, number: index + 1, name: sheet.name)
        }
    }

    /// How many rows and columns each sheet hides. A filter alone can hide thousands of rows, and the file marks them
    /// exactly like those hidden by hand.
    private func hiddenCells() throws -> [HiddenItem] {
        try onEachPage { try OfficeHiddenCells(in: package.sheetBytes($0)) }.enumerated().flatMap { index, cells in
            [(HiddenItem.Kind.hiddenRow, cells.rows), (.hiddenColumn, cells.columns)].filter { $0.1 > 0 }.map { kind, count in
                HiddenItem(kind: kind, number: index + 1, name: pages[index].name, count: count)
            }
        }
    }

    private var hiddenNames: [HiddenItem] {
        (main.child("definedNames")?.children ?? []).enumerated().compactMap { index, item in
            let name = item.attributes["name"] ?? ""
            guard item.attributes.isOn("hidden"), !Self.isOwnName(name) else { return nil }
            return HiddenItem(kind: .hiddenName, number: index + 1, name: name)
        }
    }

    /// Names Excel hides by itself, in files where nobody hid anything: for filters and newer functions, for imported
    /// data, and for the filters and print areas of custom views. It lets nobody else begin a name with "_xl".
    private static func isOwnName(_ name: String) -> Bool {
        let own = "^(_xl.*|ExternalData_[0-9]+|Z_[0-9A-F]{8}(_[0-9A-F]{4}){3}_[0-9A-F]{12}_\\.wvu\\..+)$"
        return name.range(of: own, options: .regularExpression) != nil
    }

    // MARK: Presentations

    private func hiddenSlides() throws -> [HiddenItem] {
        try onEachPage(titleIfHidden).enumerated().compactMap { index, title in
            title.map { HiddenItem(kind: .hiddenSlide, number: index + 1, name: $0) }
        }
    }

    /// Nil for a slide that is shown, empty for a hidden one without a title.
    private func titleIfHidden(_ slide: String) throws -> String? {
        let bytes = try package.bytes(slide)
        guard ["0", "false"].contains(try OfficeElement.root(of: bytes).attributes["show"]) else { return nil }
        let title = Self.shapes(try OfficeElement.parse(bytes)).first { ["title", "ctrTitle"].contains(Self.placeholder($0)) }
        return title.map { Self.lines($0).joined(separator: " ") } ?? ""
    }
}
