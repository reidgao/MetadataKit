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
/// `MetadataBackups` when that is not writable). They exist only while a save runs. Ones left by a
/// finished save are removed on the next launch, and ones that could not be restored, because the
/// file was replaced, moved or edited since, are removed after `retention`.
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

        var version = 1
        var state: State
        /// Absolute path of the original being saved.
        var original: String
        /// File name of the copy of the original, inside the journal's folder.
        var backup: String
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
    }

    /// How long a backup that could not be restored is kept before it is removed.
    public static let retention: TimeInterval = 7 * 24 * 60 * 60

    static let journalName = "journal.json"
    private static let pendingName = "journal.tmp"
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

    /// Copies the original into a new backup folder and records the save, flushing both, before
    /// anything is written to the original. The folder stays locked until `finish()` or `release()`.
    static func begin(target: URL, original: FileAttributes.Times, intendedModified: timespec,
                      removing: [String], newSize: Int64, roots: [URL] = backupRoots(),
                      started: Date = Date()) throws -> CommitJournal {
        let (directory, lock) = try createDirectory(in: roots)
        let backup = directory.appendingPathComponent(target.lastPathComponent)
        let journal = CommitJournal(
            directory: directory, backupURL: backup,
            entry: Entry(state: .writing, original: target.standardizedFileURL.path, backup: backup.lastPathComponent,
                         device: original.device, inode: UInt64(original.inode), volume: volumeIdentifier(target),
                         size: original.size, newSize: newSize, created: original.created,
                         modified: Stamp(original.modified), accessed: Stamp(original.accessed),
                         intendedModified: Stamp(intendedModified), removing: removing, started: started),
            lock: lock)
        do {
            try FileManager.default.copyItem(at: target, to: backup)
            let copy = try FileAttributes.times(backup, requireRegular: true)
            guard copy.size == original.size else { throw MetadataError.unreadable(detail: "Incomplete backup") }
            try flush(backup)
            try journal.write()
        } catch {
            journal.finish()
            throw error
        }
        return journal
    }

    /// Records that the original is fully written and flushed; the backup is no longer needed.
    func markComplete() throws {
        entry.state = .complete
        try write()
    }

    /// Marks the save complete and removes the backup.
    func finish() {
        guard lock >= 0 else { return }
        do { try markComplete() } catch {
            Self.log.error("Could not mark a save complete: \(error.localizedDescription, privacy: .public)")
        }
        do { try FileManager.default.removeItem(at: directory) } catch {
            Self.log.error("Could not remove a backup: \(error.localizedDescription, privacy: .public)")
        }
        release()
    }

    /// Leaves the journal as it is on disk, for recovery on the next launch.
    func release() {
        guard lock >= 0 else { return }
        close(lock)
        lock = -1
    }

    private func write() throws {
        try Self.store(entry, in: directory, syncing: lock)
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
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw posixError(pending) }
        guard rename(pending.path, directory.appendingPathComponent(journalName).path) == 0 else {
            throw posixError(pending)
        }
        // A directory flush is not supported everywhere; the file flushes above already order it on APFS.
        _ = fcntl(lock, F_FULLFSYNC) == 0 || fsync(lock) == 0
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
                defer { close(lock) }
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

    private static func handle(_ dir: URL, lock: Int32, now: Date, retention: TimeInterval,
                               beforeRestoring: ((URL) throws -> Void)?) -> Outcome {
        guard let entry = try? read(dir) else {
            // No journal: a folder from an older version, or a save that died before writing one,
            // in which case the original was never touched.
            return age(of: dir).map { now.timeIntervalSince($0) > retention } == true ? .swept : .retained
        }
        if entry.state == .complete { return .swept }
        do {
            let url = URL(fileURLWithPath: entry.original)
            try restore(entry, in: dir, lock: lock, beforeRestoring: beforeRestoring)
            log.notice("Restored \(url.path, privacy: .private) after an interrupted save")
            _ = remove(dir)
            return .restored(url)
        } catch {
            log.error("Left an interrupted save alone: \(error.localizedDescription, privacy: .public)")
            return now.timeIntervalSince(entry.started) > retention ? .swept : .retained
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
        let saved = try FileAttributes.times(backup, requireRegular: true)
        guard saved.size == entry.size else { throw MetadataError.unreadable(detail: "Incomplete backup") }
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
                guard isInterruptedWrite(st, volume: volumeIdentifier(target), of: entry) else {
                    throw MetadataError.writeFailed(file: target.lastPathComponent, code: ESTALE)
                }
                // Recorded before the first byte goes back, so this attempt's dates still match next time.
                var attempt = entry
                attempt.restoring = Date()
                try store(attempt, in: dir, syncing: lock)
                try beforeRestoring?(target)
                try FileAttributes.copyContents(of: backup, into: fd, url: target)
                for name in entry.removing {
                    let size = getxattr(backup.path, name, nil, 0, 0, XATTR_NOFOLLOW)
                    guard size >= 0 else { continue }
                    var value = [UInt8](repeating: 0, count: size)
                    guard getxattr(backup.path, name, &value, size, 0, XATTR_NOFOLLOW) == size,
                          fsetxattr(fd, name, value, size, 0, 0) == 0 else { throw posixError(target) }
                }
                let times = FileAttributes.Times(
                    created: entry.created, modified: entry.modified.timespec, accessed: entry.accessed.timespec,
                    changed: timespec(), device: entry.device, inode: ino_t(entry.inode), mode: st.st_mode,
                    size: entry.size, fingerprint: nil)
                try FileAttributes.restoreTimes(fd, url: target, original: times, edits: FileAttributes.SystemEdits())
                guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw posixError(target) }
            }
        }
        if let result { return try result.get() }
        throw coordinatorError ?? MetadataError.writeFailed(file: url.lastPathComponent, code: EIO)
    }

    /// The same file on the same volume, with a size between the old and new contents, and a
    /// modification date the interrupted save could have left: untouched, the one it sets at the end,
    /// or one from while it was writing. A file replaced, moved or edited later fails this.
    static func isInterruptedWrite(_ st: stat, volume: String?, of entry: Entry) -> Bool {
        guard st.st_mode & S_IFMT == S_IFREG, UInt64(st.st_ino) == entry.inode else { return false }
        if let recorded = entry.volume, let volume {
            guard recorded == volume else { return false }
        } else {
            guard st.st_dev == entry.device else { return false }
        }
        let size = Int64(st.st_size)
        guard size >= min(entry.size, entry.newSize), size <= max(entry.size, entry.newSize) else { return false }
        let modified = Stamp(st.st_mtimespec)
        if modified == entry.modified || modified == entry.intendedModified { return true }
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

    private static func flush(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(url) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw posixError(url) }
    }

    private static func posixError(_ url: URL) -> Error {
        MetadataError.writeFailed(file: url.lastPathComponent, code: errno)
    }
}
