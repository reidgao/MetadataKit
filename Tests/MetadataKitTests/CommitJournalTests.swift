import Darwin
import Foundation
import os
import Testing
@testable import MetadataKit

/// A save writes into the original through one descriptor. These tests stop a commit the way a crash,
/// force quit or power loss would (the journal is left on disk and its lock released) and check what
/// the next launch does with it.
@Suite struct CommitJournalTests {
    private static let attribute = "com.apple.metadata:kMDItemWhereFroms"
    private static let day: TimeInterval = 24 * 60 * 60

    /// A scratch original with a removable attribute, plus an empty backup root of its own.
    private struct Scratch {
        let url: URL
        let root: URL
        let bytes: Data
        let original: FileAttributes.Times

        init() throws {
            url = try Support.copy("Tracked.docx")
            root = url.deletingLastPathComponent().appendingPathComponent("Backups")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            #expect(setxattr(url.path, CommitJournalTests.attribute, "url", 3, 0, 0) == 0)
            bytes = try Data(contentsOf: url)
            original = try FileAttributes.times(url, requireRegular: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        func entries() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        }

        func begin(started: Date = Date()) throws -> CommitJournal {
            let proposed = url.deletingLastPathComponent().appendingPathComponent("changed.docx")
            try Data(repeating: 0xAA, count: bytes.count).write(to: proposed, options: .atomic)
            return try CommitJournal.begin(target: url, original: original, intendedModified: original.modified,
                                           removing: [CommitJournalTests.attribute: Array("url".utf8)], source: proposed,
                                           roots: [root], started: started)
        }

        /// What a commit has done when it dies part way: some new bytes written, the attribute gone.
        func writePartially() throws {
            let fd = open(url.path, O_RDWR | O_NOFOLLOW)
            #expect(fd >= 0)
            defer { close(fd) }
            let garbage = [UInt8](repeating: 0xAA, count: 4096)
            #expect(garbage.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) } == 4096)
            #expect(fremovexattr(fd, CommitJournalTests.attribute, 0) == 0)
        }

        func modificationDate() throws -> timespec {
            var st = stat()
            #expect(lstat(url.path, &st) == 0)
            return st.st_mtimespec
        }
    }

    @Test func interruptedCommitIsRestoredByteForByte() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        #expect(try Data(contentsOf: scratch.url) != scratch.bytes)
        journal.release()

        let report = CommitJournal.recover(roots: [scratch.root], now: Date())

        #expect(report.restored == [scratch.url.standardizedFileURL])
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
        #expect(getxattr(scratch.url.path, Self.attribute, nil, 0, 0, 0) == 3)
        let restored = try scratch.modificationDate()
        #expect(restored.tv_sec == scratch.original.modified.tv_sec && restored.tv_nsec == scratch.original.modified.tv_nsec)
        #expect(try scratch.entries().isEmpty)
    }

    @Test func commitJournalsTheBackupBeforeWritingAndCleansUp() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let replacement = scratch.url.deletingLastPathComponent().appendingPathComponent("new.docx")
        try Data("new contents".utf8).write(to: replacement)
        var observed: CommitJournal.Entry?
        try FileAttributes.commit(scratch.url, with: replacement, original: scratch.original,
                                  edits: FileAttributes.SystemEdits(), backupRoots: [scratch.root]) { journal in
            observed = try CommitJournal.read(journal.directory)
            #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
            #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
        }
        let entry = try #require(observed)
        #expect(entry.state == .writing)
        #expect(entry.original == scratch.url.standardizedFileURL.path)
        #expect(entry.inode == UInt64(scratch.original.inode))
        #expect(try String(contentsOf: scratch.url, encoding: .utf8) == "new contents")
        #expect(try scratch.entries().isEmpty)
    }

    #if DEBUG
    /// A full flush holds up every file operation on the volume, so a save has only the three its order depends on:
    /// the journal before the original changes, the original before the journal says so, and that before the save
    /// reports success. Each covers only what was handed over to the drive before it.
    @Test func commitFlushesTheVolumeOnlyWhereTheOrderMatters() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let replacement = scratch.url.deletingLastPathComponent().appendingPathComponent("new.docx")
        try Data("new contents".utf8).write(to: replacement)
        let (url, root, bytes) = (scratch.url, scratch.root, scratch.bytes)
        let steps = OSAllocatedUnfairLock(initialState: [String]())

        try DiskFlush.$observer.withValue({ step, fd in
            guard step == .full else {
                steps.withLock { $0.append("hand over \(Self.name(of: fd) ?? "?")") }
                return
            }
            let folder = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.first
            let state = folder.flatMap { try? CommitJournal.read($0) }?.state.rawValue ?? "none"
            let contents = try? Data(contentsOf: url)
            steps.withLock { $0.append("flush: journal \(state), \(contents == bytes ? "old" : "new") contents") }
        }) {
            try FileAttributes.commit(url, with: replacement, original: scratch.original,
                                      edits: FileAttributes.SystemEdits(), backupRoots: [root])
        }

        #expect(steps.withLock(\.self) == [
            "hand over original.docx", "hand over proposed", "hand over journal.tmp", "flush: journal writing, old contents",
            "flush: journal writing, new contents",
            "hand over journal.tmp", "flush: journal complete, new contents",
        ])
        #expect(try String(contentsOf: url, encoding: .utf8) == "new contents")
    }
    #endif

    private static func name(of fd: Int32) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return nil }
        let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).lastPathComponent
    }

    @Test func aFailedJournalCommitDoesNotReportSuccessOrDiscardTheBackup() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let replacement = scratch.url.deletingLastPathComponent().appendingPathComponent("new.docx")
        try Data("new contents".utf8).write(to: replacement)
        var blocked: URL?
        do {
            try FileAttributes.commit(scratch.url, with: replacement, original: scratch.original,
                                      edits: FileAttributes.SystemEdits(), backupRoots: [scratch.root]) { journal in
                // The first journal is durable. Stop the replacement being written after the original is flushed.
                let pending = journal.directory.appendingPathComponent("journal.tmp")
                try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
                blocked = pending
            }
            Issue.record("Reported success without persisting the completion record")
        } catch MetadataError.originalKept(let path, _) {
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == scratch.bytes)
        }
        try FileManager.default.removeItem(at: #require(blocked))
        let report = CommitJournal.recover(roots: [scratch.root], now: Date())
        #expect(report.restored == [scratch.url.standardizedFileURL])
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
    }

    /// A process that another thread is just starting has a copy of every descriptor for a moment. If the copy kept the
    /// lock, the next recovery would take the save for one that is still running and skip the file.
    @Test func aProcessStartedWhileASaveEndsDoesNotKeepItsLock() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        let copy = try Self.copyLock(of: journal.directory)
        defer { close(copy) }
        journal.release()

        let report = CommitJournal.recover(roots: [scratch.root], now: Date())

        #expect(report.restored == [scratch.url.standardizedFileURL])
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
    }

    @Test func aProcessStartedWhileARecoveryEndsDoesNotKeepItsLock() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        struct Killed: Error {}
        var copy: Int32 = -1
        defer { close(copy) }
        let first = CommitJournal.recover(roots: [scratch.root], now: Date()) { _ in
            copy = try Self.copyLock(of: journal.directory)
            throw Killed()
        }
        #expect(first.restored.isEmpty && copy >= 0)

        let second = CommitJournal.recover(roots: [scratch.root], now: Date())

        #expect(second.restored == [scratch.url.standardizedFileURL])
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
    }

    private static func copyLock(of directory: URL) throws -> Int32 {
        let lock = try #require((0..<getdtablesize()).first { name(of: $0) == directory.lastPathComponent })
        return fcntl(lock, F_DUPFD_CLOEXEC, 0)
    }

    @Test func anInvalidDescriptorCannotBeMaskedByFlushingAnotherFile() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let handle = try FileHandle(forWritingTo: scratch.url)
        defer { try? handle.close() }
        #expect(!DiskFlush.full(-1, or: handle.fileDescriptor))
    }

    /// Recovery writes into the original too. If it dies part way, the original carries the date of
    /// that attempt, long after the save that left the journal, and the next launch must still put it back.
    @Test func recoveryInterruptedPartWayIsFinishedOnTheNextLaunch() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let now = Date()
        let started = now.addingTimeInterval(-Self.day)
        let journal = try scratch.begin(started: started)
        try scratch.writePartially()
        // The interrupted save touched the file while it ran, a day ago.
        var crashed = [timespec(tv_sec: Int(started.timeIntervalSince1970) + 1, tv_nsec: 0),
                       timespec(tv_sec: Int(started.timeIntervalSince1970) + 1, tv_nsec: 0)]
        #expect(utimensat(AT_FDCWD, scratch.url.path, &crashed, AT_SYMLINK_NOFOLLOW) == 0)
        journal.release()

        struct Killed: Error {}
        let first = CommitJournal.recover(roots: [scratch.root], now: now) { target in
            let fd = open(target.path, O_RDWR | O_NOFOLLOW)
            defer { close(fd) }
            // A real recovery copies the original from its beginning, then dies before the suffix.
            #expect(scratch.bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, 1024, 0) } == 1024)
            throw Killed()
        }
        #expect(first.restored.isEmpty)
        #expect(try Data(contentsOf: scratch.url) != scratch.bytes)

        let second = CommitJournal.recover(roots: [scratch.root], now: Date())

        #expect(second.restored == [scratch.url.standardizedFileURL])
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
        #expect(getxattr(scratch.url.path, Self.attribute, nil, 0, 0, 0) == 3)
        #expect(try scratch.entries().isEmpty)
    }

    @Test func fileReplacedAfterTheCrashIsNotClobbered() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        // Another app saves its own version the usual way: a new file renamed over the old one.
        let saved = scratch.url.deletingLastPathComponent().appendingPathComponent("saved.tmp")
        try Data("the user's newer version".utf8).write(to: saved)
        #expect(rename(saved.path, scratch.url.path) == 0)

        let report = CommitJournal.recover(roots: [scratch.root], now: Date())

        #expect(report.restored.isEmpty)
        #expect(report.retained == 1)
        #expect(try String(contentsOf: scratch.url, encoding: .utf8) == "the user's newer version")
        #expect(try scratch.entries().count == 1)
    }

    @Test func retryableRecoveryFailureNeverExpiresTheOnlyGoodCopy() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        let later = Date().addingTimeInterval(CommitJournal.retention + Self.day)
        let failed = CommitJournal.recover(roots: [scratch.root], now: later) { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        #expect(failed.retained == 1 && failed.swept == 0 && failed.restored.isEmpty)
        #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
        let retried = CommitJournal.recover(roots: [scratch.root], now: later)
        #expect(retried.restored == [scratch.url.standardizedFileURL])
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)
    }

    @Test func recentSameSizeEditIsNotPartOfTheInterruptedSave() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        let laterEdit = Data(repeating: 0x42, count: scratch.bytes.count)
        let handle = try FileHandle(forWritingTo: scratch.url)
        try handle.write(contentsOf: laterEdit)
        try handle.close()
        let report = CommitJournal.recover(roots: [scratch.root], now: Date())
        #expect(report.retained == 1 && report.restored.isEmpty)
        #expect(try Data(contentsOf: scratch.url) == laterEdit)
        #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
    }

    @Test func sleepDuringAWriteDoesNotExpireARecognizablePartialCopy() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let now = Date()
        let journal = try scratch.begin(started: now.addingTimeInterval(-Self.day))
        // A long sleep can put the actual write outside the normal timestamp window.
        try scratch.writePartially()
        journal.release()
        let interrupted = try Data(contentsOf: scratch.url)
        let report = CommitJournal.recover(roots: [scratch.root], now: now.addingTimeInterval(CommitJournal.retention))
        #expect(report.retained == 1 && report.swept == 0 && report.restored.isEmpty)
        #expect(try Data(contentsOf: scratch.url) == interrupted)
        #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
    }

    @Test func changedDuringRecoveryIsNotReportedAsRestored() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        let replacement = Data("new document".utf8)
        let report = CommitJournal.recover(roots: [scratch.root], now: Date()) { url in
            try replacement.write(to: url, options: .atomic)
        }
        #expect(report.retained == 1 && report.restored.isEmpty)
        #expect(try Data(contentsOf: scratch.url) == replacement)
        #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
    }

    @Test func missingBackupAttributeFailsBeforeTheFirstRestoreWrite() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        let interrupted = try Data(contentsOf: scratch.url)
        #expect(removexattr(journal.backupURL.path, Self.attribute, 0) == 0)
        let report = CommitJournal.recover(roots: [scratch.root], now: Date())
        #expect(report.retained == 1 && report.restored.isEmpty)
        #expect(try Data(contentsOf: scratch.url) == interrupted)
        #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
    }

    @Test func unreadableJournalIsNotMistakenForAnOrphan() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        try Data("{".utf8).write(to: journal.directory.appendingPathComponent(CommitJournal.journalName))
        let later = Date().addingTimeInterval(CommitJournal.retention + Self.day)
        let report = CommitJournal.recover(roots: [scratch.root], now: later)
        #expect(report.retained == 1 && report.swept == 0)
        #expect(try Data(contentsOf: journal.backupURL) == scratch.bytes)
    }

    @Test func restoresBothGrowthAndTruncationAcrossBufferBoundaries() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let source = scratch.url.deletingLastPathComponent().appendingPathComponent("proposal")
        for (oldSize, newSize) in [(8, 1_200_000), (1_300_000, 14), (1_300_000, 0)] {
            let old = Data(repeating: 0x41, count: oldSize)
            let new = Data(repeating: 0x42, count: newSize)
            try old.write(to: scratch.url)
            try new.write(to: source)
            let original = try FileAttributes.times(scratch.url, requireRegular: true)
            let journal = try CommitJournal.begin(target: scratch.url, original: original,
                intendedModified: original.modified, removing: [:], source: source, roots: [scratch.root])
            let handle = try FileHandle(forWritingTo: scratch.url)
            try handle.write(contentsOf: new)
            try handle.truncate(atOffset: UInt64(new.count))
            try handle.close()
            journal.release()
            let report = CommitJournal.recover(roots: [scratch.root], now: Date())
            #expect(report.restored == [scratch.url.standardizedFileURL])
            #expect(try Data(contentsOf: scratch.url) == old)
        }
    }

    @Test func preservesAnAttributeChangedAfterTheCrash() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        #expect(setxattr(scratch.url.path, Self.attribute, "new", 3, 0, 0) == 0)
        let report = CommitJournal.recover(roots: [scratch.root], now: Date())
        #expect(report.retained == 1 && report.restored.isEmpty)
        var remaining = 3
        #expect(try FileAttributes.xattrValue(scratch.url.path, Self.attribute, remaining: &remaining) == Array("new".utf8))
    }

    #if DEBUG
    @Test func recoveryIsSealedAfterFlushingAndBeforeCleanup() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let journal = try scratch.begin()
        try scratch.writePartially()
        journal.release()
        let directory = journal.directory
        let records = OSAllocatedUnfairLock(initialState: [String]())
        let report = DiskFlush.$observer.withValue({ step, _ in
            guard step == .full else { return }
            let state = try? CommitJournal.read(directory).state.rawValue
            records.withLock { $0.append(state ?? "missing") }
        }) {
            CommitJournal.recover(roots: [scratch.root], now: Date())
        }
        #expect(records.withLock(\.self) == ["writing", "writing", "complete"])
        #expect(report.restored == [scratch.url.standardizedFileURL])
        #expect(try scratch.entries().isEmpty)
    }
    #endif

    @Test func fileEditedInPlaceLongAfterTheCrashIsNotClobbered() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let now = Date()
        let journal = try scratch.begin(started: now.addingTimeInterval(-Self.day))
        try scratch.writePartially()
        journal.release()
        // Same file, same size, edited in place a day after the interrupted save.
        let edit = Data(repeating: 0x42, count: scratch.bytes.count)
        let handle = try FileHandle(forWritingTo: scratch.url)
        try handle.write(contentsOf: edit)
        try handle.close()

        let report = CommitJournal.recover(roots: [scratch.root], now: now)

        #expect(report.restored.isEmpty)
        #expect(report.retained == 1)
        #expect(try Data(contentsOf: scratch.url) == edit)

        // Past the retention period the stale backup is swept, and the file is still left alone.
        let later = CommitJournal.recover(roots: [scratch.root], now: now.addingTimeInterval(CommitJournal.retention + Self.day))
        #expect(later.restored.isEmpty)
        #expect(later.swept == 1)
        #expect(try scratch.entries().isEmpty)
        #expect(try Data(contentsOf: scratch.url) == edit)
    }

    @Test func sweepsCompletedAndOrphanedBackupsButNotLiveOrForeignOnes() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let fm = FileManager.default
        // Completed, but the process died before removing the backup: nothing left to recover.
        let completed = try scratch.begin()
        try completed.markComplete()
        completed.release()
        // A backup folder without a journal, as older versions left behind.
        let orphan = scratch.root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: orphan, withIntermediateDirectories: false)
        try Data("unstripped original".utf8).write(to: orphan.appendingPathComponent("photo.jpg"))
        // Not created by a commit, so never touched.
        let foreign = scratch.root.appendingPathComponent("keep-me")
        try fm.createDirectory(at: foreign, withIntermediateDirectories: false)
        // A commit still running in another process holds its lock.
        let live = try scratch.begin()

        let now = Date()
        let first = CommitJournal.recover(roots: [scratch.root], now: now)
        #expect(first.swept == 1)
        #expect(!fm.fileExists(atPath: completed.directory.path))
        #expect(fm.fileExists(atPath: orphan.path))
        #expect(fm.fileExists(atPath: live.directory.path))
        #expect(try Data(contentsOf: scratch.url) == scratch.bytes)

        let later = CommitJournal.recover(roots: [scratch.root], now: now.addingTimeInterval(CommitJournal.retention + Self.day))
        #expect(later.swept == 1)
        #expect(!fm.fileExists(atPath: orphan.path))
        #expect(fm.fileExists(atPath: live.directory.path))
        #expect(fm.fileExists(atPath: foreign.path))

        live.finish()
        #expect(try scratch.entries() == ["keep-me"])
    }

    @Test func backupFolderOverrideIsHonoredOnlyInDebugBuilds() {
        let environment = ["METADATA_BACKUP_DIR": "/tmp/redirected"]
        let release = CommitJournal.backupRoots(environment: environment, allowsOverride: false)
        #expect(!release.contains(URL(fileURLWithPath: "/tmp/redirected")))
        #expect(!release.isEmpty)
        let debug = CommitJournal.backupRoots(environment: environment, allowsOverride: true)
        #expect(debug.first == URL(fileURLWithPath: "/tmp/redirected"))
    }
}
