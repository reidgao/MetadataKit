import Darwin
import Foundation
import os

/// Makes saving into an original crash safe.
///
/// A save writes the new contents into the existing file (see `FileAttributes.commit`), so a crash,
/// force quit or power loss part way through would leave the original half written. Before the first
/// byte is written, a complete copy of the original and a journal describing it are flushed to disk in
/// a private folder. The journal is marked complete once the original has been flushed too, and the
/// folder is then removed. A journal still marked as writing means the save never finished:
/// `recoverInterrupted()` puts the original back on the next launch.
///
/// Backups live in `~/Library/Application Support/Metadata/Backups/<UUID>/` (the temporary folder's
/// `MetadataBackups` when that is not writable). A completed transaction can be swept on launch.
/// A failed recovery keeps its evidence for retry, even when the volume has been offline for days.
public final class CommitJournal {
    public struct Report: Sendable, Equatable {
        /// Originals put back after an interrupted save.
        public var restored: [URL] = []
        /// Backup folders removed.
        public var swept = 0
        /// Backup folders left in place for now.
        public var retained = 0
    }

    struct Stamp: Codable, Equatable {
        var seconds: Int
        var nanoseconds: Int

        init(_ t: timespec) { seconds = t.tv_sec; nanoseconds = t.tv_nsec }
        var timespec: Darwin.timespec { Darwin.timespec(tv_sec: seconds, tv_nsec: nanoseconds) }
        var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9) }
    }

    struct Entry: Codable, Equatable {
        enum State: String, Codable { case writing, complete }

        var version = 2
        var state: State
        /// Absolute path of the original being saved.
        var original: String
        /// File name of the copy of the original, inside the journal's folder.
        var backup: String
        var backupToken: String
        var proposalToken: String?
        var device: Int32
        var inode: UInt64
        var volume: String?
        var size: Int64
        var newSize: Int64
        var created: Date
        var modified: Stamp
        var accessed: Stamp
        /// The modification date the save sets once the contents are written.
        var intendedModified: Stamp
        /// Extended attributes the save removes; restored from the backup's copies.
        var removing: [String]
        var started: Date
        /// When recovery last began writing the backup back, so a recovery that was itself
        /// interrupted is finished on the next launch.
        var restoring: Date?
        /// The next recovery may itself stop after publishing its record but before writing.
        var beforeRestore: Stamp?
    }

    /// Grace period for abandoned preparations and superseded versions only.
    public static let retention: TimeInterval = 7 * 24 * 60 * 60

    static let journalName = "journal.json"
    private static let pendingName = "journal.tmp"
    private static let proposalName = "proposed"
    private static let maxJournalSize = 1 << 20
    /// Clock difference tolerated between the journal and the file's modification date.
    private static let startSlack: TimeInterval = 5
    /// How long after the journal an interrupted write can still have touched the file.
    private static let baseWriteWindow: TimeInterval = 10 * 60
    private static let slowestWriteRate = 5_000_000.0

    static let log = Logger(subsystem: "MetadataKit", category: "CommitJournal")

    #if DEBUG
    static let allowsOverride = true
    #else
    static let allowsOverride = false
    #endif

    let directory: URL
    let backupURL: URL
    var proposalURL: URL? {
        entry.proposalToken == nil ? nil : directory.appendingPathComponent(Self.proposalName)
    }
    private var entry: Entry
    private var lock: Int32

    private init(directory: URL, backupURL: URL, entry: Entry, lock: Int32) {
        self.directory = directory
        self.backupURL = backupURL
        self.entry = entry
        self.lock = lock
    }

    deinit { release() }

    // MARK: Locations

    /// `METADATA_BACKUP_DIR` redirects backups for test runs; release builds ignore it.
    static func backupRoots(environment: [String: String] = ProcessInfo.processInfo.environment,
                            allowsOverride: Bool = allowsOverride) -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        if allowsOverride, let custom = environment["METADATA_BACKUP_DIR"], !custom.isEmpty {
            roots.append(URL(fileURLWithPath: custom))
        }
        // Kept outside the purgeable temporary folder when possible, so the copy survives a restart.
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            roots.append(support.appendingPathComponent("Metadata/Backups"))
        }
        roots.append(fm.temporaryDirectory.appendingPathComponent("MetadataBackups"))
        return roots
    }

    // MARK: Writing

    /// Keep both inputs to the forward copy. A size and modification time alone cannot tell
    /// a partially written file from another editor's in-place save after the crash.
    static func begin(target: URL, original: FileAttributes.Times, intendedModified: timespec,
                      removing: [String: [UInt8]], source: URL?, roots: [URL] = backupRoots(),
                      started: Date = Date()) throws -> CommitJournal {
        let (directory, lock) = try createDirectory(in: roots)
        let name = target.pathExtension.isEmpty ? "original" : "original." + target.pathExtension
        let backup = directory.appendingPathComponent(name)
        let proposal = directory.appendingPathComponent(proposalName)
        do {
            try FileManager.default.copyItem(at: target, to: backup)
            let copy = try FileAttributes.times(backup, requireRegular: true)
            guard copy.size == original.size, let backupToken = copy.fingerprint?.token else {
                throw MetadataError.unreadable(detail: "Incomplete backup")
            }
            let names = removing.keys.sorted()
            guard try attributes(names, in: backup) == removing else {
                throw MetadataError.unreadable(detail: "Incomplete backup attributes")
            }
            try handOver(backup)
            var newSize = original.size
            var proposalToken: String?
            if let source {
                let input = try FileAttributes.times(source, requireRegular: true)
                try FileManager.default.copyItem(at: source, to: proposal)
                let saved = try FileAttributes.times(proposal, requireRegular: true)
                guard input.size == saved.size, let token = saved.fingerprint?.token else {
                    throw MetadataError.unreadable(detail: "Incomplete staged file")
                }
                newSize = saved.size
                proposalToken = token
                try handOver(proposal)
            }
            let entry = Entry(state: .writing, original: target.standardizedFileURL.path, backup: name,
                              backupToken: backupToken, proposalToken: proposalToken,
                              device: original.device, inode: UInt64(original.inode), volume: volumeIdentifier(target),
                              size: original.size, newSize: newSize, created: original.created,
                              modified: Stamp(original.modified), accessed: Stamp(original.accessed),
                              intendedModified: Stamp(intendedModified), removing: names, started: started)
            try store(entry, in: directory, syncing: lock)
            return CommitJournal(directory: directory, backupURL: backup, entry: entry, lock: lock)
        } catch {
            _ = remove(directory)
            unlockDirectory(lock)
            throw error
        }
    }

    /// Records that the original is fully written and flushed; the backup is no longer needed.
    func markComplete() throws {
        guard entry.state != .complete else { return }
        var completed = entry
        completed.state = .complete
        try Self.store(completed, in: directory, syncing: lock)
        entry = completed
    }

    /// Marks the save complete and removes the backup.
    func finish() {
        guard lock >= 0 else { return }
        defer { release() }
        do { try markComplete() } catch {
            Self.log.error("Could not mark a save complete: \(error.localizedDescription, privacy: .public)")
            return
        }
        do { try FileManager.default.removeItem(at: directory) } catch {
            Self.log.error("Could not remove a backup: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Leaves the journal as it is on disk, for recovery on the next launch.
    func release() {
        guard lock >= 0 else { return }
        Self.unlockDirectory(lock)
        lock = -1
    }

    /// Replaces the journal in `directory` atomically and flushes it; `lock` is the folder's descriptor.
    private static func store(_ entry: Entry, in directory: URL, syncing lock: Int32) throws {
        let data = try JSONEncoder().encode(entry)
        let pending = directory.appendingPathComponent(pendingName)
        let fd = open(pending.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError(pending) }
        defer { close(fd) }
        try data.withUnsafeBytes { p in
            guard let base = p.baseAddress else { throw MetadataError.unreadable(detail: "Empty journal") }
            var done = 0
            while done < p.count {
                let n = Darwin.write(fd, base + done, p.count - done)
                guard n > 0 else { throw posixError(pending) }
                done += n
            }
        }
        guard DiskFlush.handOver(fd), rename(pending.path, directory.appendingPathComponent(journalName).path) == 0 else {
            throw posixError(pending)
        }
        // This makes the new name permanent, and with it the journal and the backup, which were handed over before.
        guard DiskFlush.full(lock, or: fd) else { throw posixError(pending) }
    }

    private static func createDirectory(in roots: [URL]) throws -> (URL, Int32) {
        let token = UUID().uuidString
        var lastError: Error?
        for root in roots {
            let dir = root.appendingPathComponent(token)
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                guard mkdir(dir.path, 0o700) == 0 else { throw posixError(dir) }
                guard let lock = lockDirectory(dir, wait: true) else {
                    try? FileManager.default.removeItem(at: dir)
                    throw posixError(dir)
                }
                return (dir, lock)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? MetadataError.unreadable(detail: "Unable to create safety backup directory.")
    }

    // MARK: Recovery

    /// Puts back every original whose save was interrupted and removes backups that are no longer
    /// needed. Call once at launch, before any file is opened.
    @discardableResult
    public static func recoverInterrupted() -> Report {
        let report = recover(roots: backupRoots(), now: Date())
        if report != Report() {
            log.notice("Restored \(report.restored.count) interrupted saves, removed \(report.swept) backups, kept \(report.retained)")
        }
        return report
    }

    /// `beforeRestoring` runs right before the backup is written back; tests use it to stop there.
    static func recover(roots: [URL], now: Date, retention: TimeInterval = retention,
                        beforeRestoring: ((URL) throws -> Void)? = nil) -> Report {
        var report = Report()
        let fm = FileManager.default
        for root in roots {
            guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for name in names.sorted() where UUID(uuidString: name) != nil {
                let dir = root.appendingPathComponent(name)
                // A save still running in another process holds the lock; a crashed one released it.
                guard let lock = lockDirectory(dir, wait: false) else { continue }
                defer { unlockDirectory(lock) }
                switch handle(dir, lock: lock, now: now, retention: retention, beforeRestoring: beforeRestoring) {
                case .restored(let url): report.restored.append(url)
                case .swept: report.swept += remove(dir) ? 1 : 0
                case .retained: report.retained += 1
                }
            }
        }
        return report
    }

    private enum Outcome {
        case restored(URL)
        case swept
        case retained
    }

    private enum RecoveryError: Error { case superseded, changed, incomplete }

    private static func handle(_ dir: URL, lock: Int32, now: Date, retention: TimeInterval,
                               beforeRestoring: ((URL) throws -> Void)?) -> Outcome {
        var st = stat()
        if lstat(dir.appendingPathComponent(journalName).path, &st) != 0, errno == ENOENT {
            // A crash before publishing the first journal cannot have touched the original.
            return age(of: dir).map { now.timeIntervalSince($0) > retention } == true ? .swept : .retained
        }
        guard let entry = try? read(dir), entry.version == 2 else { return .retained }
        if entry.state == .complete { return .swept }
        do {
            let url = URL(fileURLWithPath: entry.original)
            try restore(entry, in: dir, lock: lock, beforeRestoring: beforeRestoring)
            log.notice("Restored \(url.path, privacy: .private) after an interrupted save")
            _ = remove(dir)
            return .restored(url)
        } catch RecoveryError.superseded {
            return now.timeIntervalSince(entry.started) > retention ? .swept : .retained
        } catch {
            log.error("Left an interrupted save alone: \(error.localizedDescription, privacy: .public)")
            return .retained
        }
    }

    static func read(_ dir: URL) throws -> Entry {
        let url = dir.appendingPathComponent(journalName)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(url) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try handle.read(upToCount: maxJournalSize) else { throw MetadataError.malformed(detail: "Journal") }
        return try JSONDecoder().decode(Entry.self, from: data)
    }

    /// Writes the backup back into the original, only while the original is still the file the save
    /// was writing into and nothing else has changed it since.
    private static func restore(_ entry: Entry, in dir: URL, lock: Int32,
                                beforeRestoring: ((URL) throws -> Void)?) throws {
        let backup = dir.appendingPathComponent(entry.backup)
        guard FileFingerprint(backup)?.token == entry.backupToken else { throw RecoveryError.incomplete }
        let proposal = dir.appendingPathComponent(proposalName)
        if let token = entry.proposalToken {
            guard FileFingerprint(proposal)?.token == token else { throw RecoveryError.incomplete }
        }
        let savedAttributes = try attributes(entry.removing, in: backup)
        let url = URL(fileURLWithPath: entry.original)
        var coordinatorError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinatorError) { target in
            result = Result {
                let fd = open(target.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw posixError(target) }
                defer { close(fd) }
                var st = stat()
                guard fstat(fd, &st) == 0 else { throw posixError(target) }
                guard let observed = FileFingerprint(descriptor: fd) else { throw RecoveryError.changed }
                guard matchesTarget(st, volume: volumeIdentifier(target), of: entry),
                      try matchesCopy(fd, size: st.st_size, backup: backup,
                                      proposed: entry.proposalToken == nil ? nil : proposal) else {
                    throw RecoveryError.superseded
                }
                // A long system sleep or stalled drive can move a real interrupted copy
                // outside our clock window. Its backup is still needed, even after a week.
                guard matchesWriteTime(st, of: entry) else { throw RecoveryError.changed }
                for (name, bytes) in savedAttributes {
                    if fgetxattr(fd, name, nil, 0, 0, 0) < 0 {
                        guard errno == ENOATTR else { throw posixError(target) }
                    } else {
                        var remaining = bytes.count
                        guard try FileAttributes.xattrValue(target.path, name, remaining: &remaining) == bytes else {
                            throw RecoveryError.changed
                        }
                    }
                }
                // Recorded before the first byte goes back, so this attempt's dates still match next time.
                var attempt = entry
                attempt.restoring = Date()
                attempt.beforeRestore = Stamp(st.st_mtimespec)
                try store(attempt, in: dir, syncing: lock)
                try beforeRestoring?(target)
                guard FileFingerprint(target) == observed, FileFingerprint(descriptor: fd) == observed,
                      FileFingerprint(backup)?.token == entry.backupToken else { throw RecoveryError.changed }
                if entry.proposalToken != nil {
                    try FileAttributes.copyContents(of: backup, into: fd, url: target)
                }
                for (name, value) in savedAttributes {
                    guard value.withUnsafeBytes({ fsetxattr(fd, name, $0.baseAddress, $0.count, 0, 0) }) == 0 else {
                        throw posixError(target)
                    }
                }
                let times = FileAttributes.Times(
                    created: entry.created, modified: entry.modified.timespec, accessed: entry.accessed.timespec,
                    changed: timespec(), device: entry.device, inode: ino_t(entry.inode), mode: st.st_mode,
                    size: entry.size, fingerprint: nil)
                try FileAttributes.restoreTimes(fd, url: target, original: times, edits: FileAttributes.SystemEdits())
                guard DiskFlush.full(fd) else { throw posixError(target) }
                var current = stat()
                guard lstat(target.path, &current) == 0, current.st_ino == st.st_ino,
                      current.st_dev == st.st_dev else { throw RecoveryError.changed }
                // A crash or cleanup failure must never replay a finished recovery over later edits.
                attempt.state = .complete
                try store(attempt, in: dir, syncing: lock)
            }
        }
        if let result { return try result.get() }
        throw coordinatorError ?? MetadataError.writeFailed(file: url.lastPathComponent, code: EIO)
    }

    private static func attributes(_ names: [String], in file: URL) throws -> [String: [UInt8]] {
        var remaining = FileAttributes.maxAttributeBytes
        var values: [String: [UInt8]] = [:]
        for name in names {
            values[name] = try FileAttributes.xattrValue(file.path, name, remaining: &remaining)
        }
        return values
    }

    /// Forward writes and rollback both copy from byte zero. The only possible layout
    /// is a restored prefix, a run of proposed bytes and an untouched original suffix.
    /// Compare in bounded chunks, including when either file grows or shrinks.
    private static func matchesCopy(_ fd: Int32, size: off_t, backup: URL, proposed: URL?) throws -> Bool {
        let current = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let original = try FileHandle(forReadingFrom: backup)
        defer { try? original.close() }
        let replacement = try proposed.map { try FileHandle(forReadingFrom: $0) }
        defer { try? replacement?.close() }
        var remaining = size
        enum Part { case restored, proposed, untouched }
        var part = Part.restored
        while remaining > 0 {
            let count = Int(min(remaining, 1 << 20))
            guard let bytes = try current.read(upToCount: count), bytes.count == count else {
                throw RecoveryError.incomplete
            }
            let old = try original.read(upToCount: count) ?? Data()
            let new = try replacement?.read(upToCount: count) ?? Data()
            remaining -= off_t(count)
            // Only the chunks crossing a copy boundary need per-byte comparisons.
            if part != .proposed && bytes == old { continue }
            if part != .untouched && bytes == new {
                part = .proposed
                continue
            }
            if part == .proposed && bytes == old {
                part = .untouched
                continue
            }
            for i in bytes.indices {
                let fromOld = i < old.count && bytes[i] == old[i]
                let fromNew = i < new.count && bytes[i] == new[i]
                switch part {
                case .restored where !fromOld:
                    guard fromNew else { return false }
                    part = .proposed
                case .proposed where !fromNew:
                    guard fromOld else { return false }
                    part = .untouched
                case .untouched where !fromOld: return false
                default: break
                }
            }
        }
        return true
    }

    private static func matchesTarget(_ st: stat, volume: String?, of entry: Entry) -> Bool {
        guard st.st_mode & S_IFMT == S_IFREG, UInt64(st.st_ino) == entry.inode else { return false }
        if let recorded = entry.volume, let volume {
            guard recorded == volume else { return false }
        } else {
            guard st.st_dev == entry.device else { return false }
        }
        let size = Int64(st.st_size)
        return size >= min(entry.size, entry.newSize) && size <= max(entry.size, entry.newSize)
    }

    private static func matchesWriteTime(_ st: stat, of entry: Entry) -> Bool {
        let modified = Stamp(st.st_mtimespec)
        if modified == entry.modified || modified == entry.intendedModified || modified == entry.beforeRestore { return true }
        let window = baseWriteWindow + Double(max(entry.size, entry.newSize)) / slowestWriteRate
        return [entry.started, entry.restoring].contains { start in
            guard let start else { return false }
            let offset = modified.date.timeIntervalSince(start)
            return offset >= -startSlack && offset <= window
        }
    }

    // MARK: Helpers

    private static func lockDirectory(_ dir: URL, wait: Bool) -> Int32? {
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | (wait ? 0 : LOCK_NB)) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Closing alone is not enough. A process that another thread is just starting has a copy of the descriptor for a
    /// moment, and the lock lasts until the last copy is closed.
    private static func unlockDirectory(_ lock: Int32) {
        flock(lock, LOCK_UN)
        close(lock)
    }

    private static func remove(_ dir: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.path) else { return true }
        do {
            try FileManager.default.removeItem(at: dir)
            return true
        } catch {
            log.error("Could not remove a backup: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func age(of dir: URL) -> Date? {
        let values = try? dir.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }

    private static func volumeIdentifier(_ url: URL) -> String? {
        try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    private static func handOver(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(url) }
        defer { close(fd) }
        guard DiskFlush.handOver(fd) else { throw posixError(url) }
    }

    private static func posixError(_ url: URL) -> Error {
        MetadataError.writeFailed(file: url.lastPathComponent, code: errno)
    }
}
