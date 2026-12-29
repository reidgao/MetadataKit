import Foundation

/// Something that is in the file but isn't shown, so whoever gets the file can bring it back.
public struct HiddenItem: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        /// Excel lists it under Unhide.
        case hiddenSheet
        /// Excel doesn't list it; it takes the Visual Basic editor to show it again.
        case veryHiddenSheet
        /// Rows or columns of a sheet, hidden by hand, by a group that is closed or by a filter. Only those that hold
        /// something count.
        case hiddenRow, hiddenColumn
        /// A name for a cell, a value or a formula that Excel's Name Manager leaves out.
        case hiddenName
        /// Skipped when presenting, but there for anyone who opens the file.
        case hiddenSlide
    }

    public let kind: Kind
    /// Its place among all sheets, slides or names, counted from 1. Rows and columns have their sheet's.
    public let number: Int
    /// The name, the slide's title, or for rows and columns the sheet's name; empty when there is none.
    public let name: String
    /// How many rows or columns the sheet hides; 1 for everything else.
    public let count: Int
    public var id: String { "\(kind.rawValue)\(number)" }

    init(kind: Kind, number: Int, name: String, count: Int = 1) {
        self.kind = kind
        self.number = number
        self.name = name
        self.count = count
    }

    /// What a workbook or presentation doesn't show. Other formats have none.
    public static func read(_ url: URL) throws -> [HiddenItem] {
        OfficeReview.supports(url) ? try OfficeReview(contentsOf: url).hidden() : []
    }
}
