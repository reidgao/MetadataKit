import CryptoKit
import Foundation

/// A record of the checks performed locally. Neither the metadata values nor the file path
/// belong in a report that can travel with the cleaned document.
public struct SanitizationCertificate: Codable, Equatable, Sendable {
    public struct FindingSummary: Codable, Equatable, Sendable {
        public let category: String
        public let count: Int
    }

    public let certificateID: String
    public let generatedAt: String
    public let fileName: String
    public let beforeSHA256: String
    public let afterSHA256: String
    public let beforeByteCount: Int
    public let afterByteCount: Int
    public let beforeFindings: [FindingSummary]
    public let afterFindings: [FindingSummary]
    public let beforeRevisionCount: Int
    public let afterRevisionCount: Int
    public let beforeChangeCount: Int
    public let afterChangeCount: Int
    public let beforeFakeRedactionCount: Int
    public let afterFakeRedactionCount: Int
    public let removedFieldCount: Int
    public let historyScrubbed: Bool
    public let verifiedClean: Bool

    /// Raw evidence is kept only for the duration of inspection, never encoded.
    public struct Inspection: Sendable {
        public let sections: [FieldSection]
        public let findings: [Finding]
        public let details: [Detail]
        public let history: ChangeHistory?
        /// False when there is none, and when the file is signed or encrypted.
        public let hasRemovableHistory: Bool
        public let fakeRedactions: [FakeRedactionFinding]
        fileprivate let stamp: FileFingerprint

        public var hasRisks: Bool {
            !findings.isEmpty || !details.isEmpty || history?.hasRecordedChanges == true || !fakeRedactions.isEmpty
        }

        public static func read(_ url: URL, exiftool: ExifTool) async throws -> Self {
            guard let stamp = FileFingerprint(url, followingSymlinks: true) else { throw CocoaError(.fileReadUnknown) }
            let sections = try await MetadataFile.load(url, exiftool: exiftool, strict: true)
            let ext = url.pathExtension.lowercased()
            let history = ChangeHistory.read(url)
            if ["pdf", "docx", "docm", "dotx", "dotm"].contains(ext), history == nil {
                throw MetadataError.unreadable(detail: "Could not inspect document history")
            }
            let redactions = ext == "pdf" ? try FakeRedactionDetector.inspect(in: url) : []
            let result = Self(sections: sections, findings: Findings.analyze(sections),
                              details: Details.find(in: sections), history: history,
                              hasRemovableHistory: history?.hasRecordedChanges == true && HistoryCleaner.obstacle(url) == nil,
                              fakeRedactions: redactions, stamp: stamp)
            try result.checkUnchanged(url)
            return result
        }

        public func checkUnchanged(_ url: URL) throws {
            guard stamp == FileFingerprint(url, followingSymlinks: true) else { throw CocoaError(.fileReadUnknown) }
        }

        /// macOS adds access records when the file is opened; they say nothing about its contents.
        fileprivate var populatedFields: Set<FieldID> {
            Set(sections.filter { $0.title != PhotoPeople.sidecarSectionTitle }.flatMap(\.fields).filter {
                !$0.value.isEmpty && $0.id.group != FileAttributes.systemGroup && $0.id.group != "Composite"
                    && !($0.id.group == FileAttributes.xattrGroup && FileFingerprint.accessRecords.contains($0.id.name))
            }.map(\.id))
        }

        public func removedFieldCount(since previous: Self) -> Int {
            previous.populatedFields.subtracting(populatedFields).count
        }

        public func audit(of url: URL) throws -> Audit {
            let digest = try sha256Hex(of: url)
            try checkUnchanged(url)
            var counts = findings.map { FindingSummary(category: $0.kind.rawValue, count: $0.fields.count) }
            for kind in Detail.Kind.allCases {
                let count = details.lazy.filter { $0.kind == kind }.count
                if count > 0 { counts.append(FindingSummary(category: "detail." + kind.rawValue, count: count)) }
            }
            return Audit(sha256: digest.hash, byteCount: digest.size, findings: counts,
                         revisionCount: history?.revisions ?? 0, recordedChangeCount: history?.recordedChangeCount ?? 0,
                         fakeRedactionCount: fakeRedactions.count, fields: populatedFields)
        }
    }

    public struct Audit: Equatable, Sendable {
        public let sha256: String
        public let byteCount: Int
        public let findings: [FindingSummary]
        public let revisionCount: Int
        public let recordedChangeCount: Int
        public let fakeRedactionCount: Int
        let fields: Set<FieldID>

        var hasHistory: Bool { revisionCount > 1 || recordedChangeCount > 0 }
        public var hasRisks: Bool { !findings.isEmpty || hasHistory || fakeRedactionCount > 0 }

        public static func read(_ url: URL, exiftool: ExifTool) async throws -> Audit {
            try await Inspection.read(url, exiftool: exiftool).audit(of: url)
        }
    }

    public init(fileName: String, before: Audit, after: Audit) {
        certificateID = UUID().uuidString
        generatedAt = ISO8601DateFormatter().string(from: Date())
        self.fileName = (fileName as NSString).lastPathComponent
        beforeSHA256 = before.sha256
        afterSHA256 = after.sha256
        beforeByteCount = before.byteCount
        afterByteCount = after.byteCount
        beforeFindings = before.findings
        afterFindings = after.findings
        beforeRevisionCount = before.revisionCount
        afterRevisionCount = after.revisionCount
        beforeChangeCount = before.recordedChangeCount
        afterChangeCount = after.recordedChangeCount
        beforeFakeRedactionCount = before.fakeRedactionCount
        afterFakeRedactionCount = after.fakeRedactionCount
        removedFieldCount = before.fields.subtracting(after.fields).count
        historyScrubbed = before.hasHistory && !after.hasHistory
        verifiedClean = !after.hasRisks
    }

    public static func sha256Hex(of url: URL) throws -> (hash: String, size: Int) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var count = 0
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
            count += data.count
        }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), count)
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }
}
