import Darwin
import Foundation
import Testing
@testable import MetadataKit

/// macOS records who opened a file and when in extended attributes. Dragging a file into the app,
/// opening it from Finder or showing it in Recents writes them, which moves the inode change time.
@Suite struct FileFingerprintTests {
    private static func changeTime(_ url: URL) -> timespec {
        var st = stat()
        _ = lstat(url.path, &st)
        return st.st_ctimespec
    }

    private static func set(_ name: String, _ value: [UInt8], on url: URL) {
        let result = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, $0.count, 0, 0) }
        #expect(result == 0, "setxattr \(name) failed with errno \(errno)")
    }

    /// What LaunchServices and the access control system write after a drag or an open.
    private static func recordAccess(to url: URL) {
        var seconds = UInt64(Date().timeIntervalSince1970)
        var nanos: UInt64 = 1
        let lastUsed = withUnsafeBytes(of: &seconds) { Array($0) } + withUnsafeBytes(of: &nanos) { Array($0) }
        set("com.apple.lastuseddate#PS", lastUsed, on: url)
        set("com.apple.quarantine", Array("0081;6762f5c1;Safari;".utf8), on: url)
    }

    private static func pause() { usleep(20_000) }

    @Test func oversizedListSkipsAllocationAndReads() {
        let digest = FileFingerprint.attributeDigest(list: { buffer, _ in
            #expect(buffer == nil)
            return (64 << 10) + 1
        }, get: { _, _, _ in
            Issue.record("Unexpected attribute read")
            return -1
        })
        #expect(digest == nil)
    }

    private static func twoNames(_ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int {
        let bytes = "a\0b".utf8CString
        if let buffer, size == bytes.count {
            for (offset, byte) in bytes.enumerated() { buffer[offset] = byte }
        }
        return bytes.count
    }

    @Test(arguments: [16 << 20, (16 << 20) + 1])
    func budgetAppliesToTheSumOfAttributeValues(_ secondSize: Int) {
        var reads: [String] = []
        let digest = FileFingerprint.attributeDigest(list: Self.twoNames) { name, buffer, _ in
            if buffer != nil { reads.append(name) }
            return name == "a" ? 1 : secondSize
        }
        #expect(reads == ["a"])
        #expect(digest == nil)
    }

    @Test(arguments: [-1, 0, 2])
    func unreadableOrChangedAttributeDiscardsTheDigest(_ read: Int) {
        let digest = FileFingerprint.attributeDigest(list: Self.twoNames) { _, buffer, _ in
            buffer == nil ? 1 : read
        }
        #expect(digest == nil)
    }

    @Test func accessBookkeepingKeepsTheFingerprint() throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try #require(FileFingerprint(url))
        let changed = Self.changeTime(url)
        Self.pause()
        Self.recordAccess(to: url)
        let after = Self.changeTime(url)
        #expect(changed.tv_sec != after.tv_sec || changed.tv_nsec != after.tv_nsec)
        #expect(FileFingerprint(url) == before)
    }

    @Test func accessBookkeepingKeepsInspectionsAndWritesValid() async throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let inspection = try await SanitizationCertificate.Inspection.read(url, exiftool: Support.exiftool)
        let original = try FileAttributes.times(url, requireRegular: true)
        let audit = try inspection.audit(of: url)
        Self.pause()
        Self.recordAccess(to: url)
        try inspection.checkUnchanged(url)
        try FileAttributes.verify(url, original: original)
        let reread = try await SanitizationCertificate.Inspection.read(url, exiftool: Support.exiftool)
        #expect(try reread.audit(of: url) == audit)
    }

    @Test func contentRewrittenInPlaceWithRestoredDatesIsDetected() throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try #require(FileFingerprint(url))
        let original = try FileAttributes.times(url, requireRegular: true)
        Self.pause()
        let fd = open(url.path, O_WRONLY)
        #expect(fd >= 0)
        var byte: UInt8 = 0x58
        #expect(pwrite(fd, &byte, 1, 40) == 1)
        var times = [original.accessed, original.modified]
        #expect(futimens(fd, &times) == 0)
        close(fd)
        let restored = try FileAttributes.times(url, requireRegular: true)
        #expect(restored.size == original.size)
        #expect(restored.modified.tv_sec == original.modified.tv_sec && restored.modified.tv_nsec == original.modified.tv_nsec)
        #expect(FileFingerprint(url) != before)
        #expect(throws: MetadataError.self) { try FileAttributes.verify(url, original: original) }
    }

    @Test(arguments: [
        "com.apple.metadata:_kMDItemUserTags", "com.apple.metadata:kMDItemWhereFroms",
        "com.apple.metadata:kMDItemFinderComment", "com.example.other",
    ])
    func attributesTheAppReadsAreDetected(_ name: String) async throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try #require(FileFingerprint(url))
        let inspection = try await SanitizationCertificate.Inspection.read(url, exiftool: Support.exiftool)
        Self.set(name, Array("changed".utf8), on: url)
        #expect(FileFingerprint(url) != before)
        #expect(throws: (any Error).self) { try inspection.checkUnchanged(url) }
    }

    @Test func replacedFilesAreDetected() throws {
        let url = try Support.copy("Tracked.docx")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try #require(FileFingerprint(url))
        try Data(contentsOf: url).write(to: url, options: .atomic)
        #expect(FileFingerprint(url) != before)
    }

    @Test func onlyRegularFilesHaveFingerprints() throws {
        let url = try Support.copy("Tracked.docx")
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appendingPathComponent("link.docx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(FileFingerprint(folder) == nil)
        #expect(FileFingerprint(link) == nil)
        #expect(FileFingerprint(link, followingSymlinks: true) == FileFingerprint(url))
    }
}
