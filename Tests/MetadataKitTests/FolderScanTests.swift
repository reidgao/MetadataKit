import Foundation
import Testing
@testable import MetadataKit

/// Shortcuts taken so that a folder of thousands of files can be read quickly. Each must give the same
/// answer as the slower way it replaced.
@Suite struct FolderScanTests {
    private static let fixtures = [
        "DirectInfo.pdf", "Edited.pdf", "Embedded.doc", "ExifTool.jpg", "Malformed.pdf", "OOXML.docx", "PDF.pdf",
        "Real.docx", "Revisions.pdf", "SharedRef.pdf", "Signed.pdf", "Streamed.docx", "Tracked.docx", "XRefStream.pdf",
    ]

    // MARK: History

    @Test(arguments: fixtures) func removableHistoryMatchesTheFullComparison(name: String) {
        let url = Support.fixture(name)
        let expected = HistoryCleaner.supports(url) && HistoryCleaner.obstacle(url) == nil
            && ChangeHistory.read(url)?.hasRecordedChanges == true
        #expect(HistoryCleaner.hasRemovableHistory(url) == expected)
    }

    @Test func theFixturesCoverBothAnswers() {
        let removable = Self.fixtures.filter { HistoryCleaner.hasRemovableHistory(Support.fixture($0)) }
        #expect(removable.contains("Edited.pdf") && removable.contains("Revisions.pdf") && removable.contains("Tracked.docx"))
        #expect(!removable.contains("PDF.pdf") && !removable.contains("Signed.pdf") && !removable.contains("Real.docx"))
    }

    @Test func aRevisionThatCannotBeOpenedLeavesNothingToRemove() throws {
        let url = try Support.copy("PDF.pdf")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // Two end markers, but the first "revision" is not a document.
        try (Data("%PDF-1.4\nnot a document\n%%EOF\n".utf8) + Data(contentsOf: url)).write(to: url)
        #expect(ChangeHistory.read(url) == nil)
        #expect(!HistoryCleaner.hasRemovableHistory(url))
    }

    /// Plans are made for every loaded file whenever an option changes, some of them on the main thread.
    @Test func planningNeverReadsTheFile() {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).pdf")
        for (recorded, mode) in [(true, BatchRemoveMode.allMetadata(removeHistory: true)), (false, .allMetadata(removeHistory: true)),
                                 (true, .allMetadata(removeHistory: false))] {
            let plan = BatchPlanner.planRemoval(url: missing, sections: [], hasRemovableHistory: recorded, mode: mode)
            guard case .allMetadata(let wanted) = mode else { return }
            #expect(plan.removesHistory == (recorded && wanted))
            #expect(plan.changes.removeHistory == plan.removesHistory)
        }
        let template = MetadataTemplate(name: "Clean", rules: [], removeHistory: true)
        #expect(BatchPlanner.planTemplate(url: missing, sections: [], hasRemovableHistory: true, template: template).removesHistory)
        #expect(!BatchPlanner.planTemplate(url: missing, sections: [], hasRemovableHistory: false, template: template).removesHistory)
    }

    // MARK: Searching

    @Test func endMarkerSplitAcrossTwoSearchesIsCounted() {
        let bytes = Data(repeating: 0, count: (1 << 20) - 2) + Data("%%EOF".utf8)
        #expect(PDFHistory.revisionEnds(in: bytes) == [bytes.count])
        #expect(PDFFile.find([], in: [1, 2], from: 0, limit: 2) == nil)
    }

    @Test func byteSearchMatchesAPlainComparison() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            // A tiny alphabet makes partial and overlapping matches common.
            let hay = (0..<Int.random(in: 0...60, using: &random)).map { _ in UInt8.random(in: 0...2, using: &random) }
            let needle = (0..<Int.random(in: 1...4, using: &random)).map { _ in UInt8.random(in: 0...2, using: &random) }
            let from = Int.random(in: 0...70, using: &random), limit = Int.random(in: 0...70, using: &random)
            let hits = hay.indices.filter { hay[$0...].starts(with: needle) }
            #expect(PDFFile.find(needle, in: hay, from: from, limit: limit) == hits.first { $0 >= from && $0 <= from + limit },
                    "\(needle) in \(hay) from \(from), limit \(limit)")
            #expect(PDFFile.findLast(needle, in: hay, within: limit) == hits.last { $0 >= hay.count - limit },
                    "last \(needle) in \(hay) within \(limit)")
        }
    }

    // MARK: Dates

    private static let dates = [
        "2024-05-06 07:08:09+08:00", "2024-05-06 07:08:09.250-04:00", "2024-05-06 07:08:09Z", "2024-05-06 07:08:09", "2024-05-06 07:08",
        "2024:05:06 07:08:09+08:00", "2024:05:06 07:08:09", "2024-05-06", "2024:05:06", "2024-05-06T07:08:09Z",
        "2024-05-06T07:08:09.123Z", "2024-05-06T07:08:09+0800", "  2024-05-06 07:08:09  ", "0000:00:00 00:00:00", "2024-13-45", "",
        "1601-01-01 00:00:00", "9999-12-31 23:59:59", "2024", "yesterday", "2024-05-06 07:08:09 PM", "2024-5-6", "24-05-06",
    ]

    /// The original implementation: new formatters for every call.
    private static func freshParse(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for format in [
            "yyyy-MM-dd HH:mm:ssXXXXX", "yyyy-MM-dd HH:mm:ss.SSSXXXXX", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
            "yyyy:MM:dd HH:mm:ssXXXXX", "yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd", "yyyy:MM:dd",
        ] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    private static func freshDisplay(_ date: Date, in zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = zone
        return formatter.string(from: date)
    }

    @Test func datesReadAndShowAsWithNewFormatters() throws {
        let zones = try [TimeZone.current] + ["UTC", "Asia/Shanghai", "America/New_York"].map { try #require(TimeZone(identifier: $0)) }
        for text in Self.dates {
            #expect(DateText.parse(text) == Self.freshParse(text), "\(text)")
        }
        for date in Self.dates.compactMap(Self.freshParse) + [.distantPast, .distantFuture, Date(timeIntervalSince1970: 1_699_999_999.75)] {
            #expect(DateText.display(date) == Self.freshDisplay(date, in: .current))
            for zone in zones { #expect(DateText.display(date, in: zone) == Self.freshDisplay(date, in: zone)) }
        }
    }

    @Test func datesStayCorrectWhenManyFilesAreReadAtOnce() async throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let expected = Self.dates.map { text in
            let date = Self.freshParse(text)
            return (text, date, date.map { Self.freshDisplay($0, in: .current) }, date.map { Self.freshDisplay($0, in: shanghai) })
        }
        let wrong = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    (0..<40).reduce(0) { count, _ in
                        count + expected.count { text, date, here, there in
                            DateText.parse(text) != date || date.map { DateText.display($0) } != here
                                || date.map { DateText.display($0, in: shanghai) } != there
                        }
                    }
                }
            }
            return await group.reduce(0, +)
        }
        #expect(wrong == 0)
    }
}
