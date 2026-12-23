import Darwin
import Foundation

/// File system level metadata: dates, permissions and extended attributes. Saving writes the
/// new contents into the existing file, so its identity, Date Added, extended attributes,
/// ACLs and flags stay as they were, and the original timestamps are put back afterwards.
enum FileAttributes {
    static let systemGroup = "System"
    static let xattrGroup = "XAttr"

    struct Times {
        var created: Date
        var modified: timespec
        var accessed: timespec
        var changed: timespec
        var device: dev_t
        var inode: ino_t
        var mode: mode_t
        var size: Int64
        /// Only taken for regular files, the ones a write can be checked against.
        var fingerprint: FileFingerprint?
    }

    static func times(_ url: URL, requireRegular: Bool = false) throws -> Times {
        var st = stat()
        if requireRegular {
            guard lstat(url.path, &st) == 0 else { throw posixError(url) }
            guard st.st_mode & S_IFMT == S_IFREG else {
                throw MetadataError.notEditable(field: url.lastPathComponent)
            }
        } else {
            guard stat(url.path, &st) == 0 else { throw posixError(url) }
        }
        return Times(
            created: date(st.st_birthtimespec), modified: st.st_mtimespec, accessed: st.st_atimespec,
            changed: st.st_ctimespec, device: st.st_dev, inode: st.st_ino, mode: st.st_mode, size: Int64(st.st_size),
            fingerprint: requireRegular ? FileFingerprint(url) : nil)
    }

    // MARK: Reading

    static func sections(_ url: URL) throws -> [FieldSection] {
        let t = try times(url)
        func dateField(_ name: String, _ d: Date, editable: Bool) -> Field {
            Field(id: FieldID(group: systemGroup, name: name), value: DateText.display(d), isEditable: editable, isDeletable: false, kind: .date)
        }
        let system = FieldSection(title: systemGroup, fields: [
            Field(id: FieldID(group: systemGroup, name: "FileSize"),
                  value: ByteCountFormatter.string(fromByteCount: t.size, countStyle: .file), isEditable: false, isDeletable: false),
            dateField("FileCreateDate", t.created, editable: true),
            dateField("FileModifyDate", date(t.modified), editable: true),
            dateField("FileAccessDate", date(t.accessed), editable: true),
            dateField("FileInodeChangeDate", date(t.changed), editable: false),
            Field(id: FieldID(group: systemGroup, name: "FilePermissions"), value: permissions(t.mode), isEditable: false, isDeletable: false),
        ])
        var remaining = maxAttributeBytes
        let attributes = try xattrNames(url.path).map { name in
            if name == "com.apple.ResourceFork" {
                let size = getxattr(url.path, name, nil, 0, 0, 0)
                guard size >= 0 else { throw MetadataError.unreadable(detail: "Resource fork") }
                return Field(id: FieldID(group: xattrGroup, name: name), value: "(Binary data \(size) bytes)",
                             isEditable: false, isDeletable: false, kind: .binary, label: label(name))
            }
            let (text, kind) = try describe(name: name, value: xattrValue(url.path, name, remaining: &remaining))
            return Field(id: FieldID(group: xattrGroup, name: name), value: text, isEditable: false,
                         isDeletable: removable.contains(name), kind: kind, label: label(name))
        }
        return [system] + (attributes.isEmpty ? [] : [FieldSection(title: xattrGroup, fields: attributes)])
    }

    // Keep resource forks, trust labels, Finder flags and unrecognised attributes out of every wipe.
    private static let removable: Set<String> = [
        "com.apple.metadata:kMDItemWhereFroms", "com.apple.metadata:kMDItemDownloadedDate",
        "com.apple.metadata:kMDItemFinderComment", "com.apple.metadata:_kMDItemUserTags", "com.apple.lastuseddate#PS"
    ]

    private static func label(_ name: String) -> String {
        let known = [
            "com.apple.quarantine": "Quarantine", "com.apple.FinderInfo": "FinderInfo", "com.apple.ResourceFork": "ResourceFork",
            "com.apple.lastuseddate#PS": "LastUsedDate", "com.apple.TextEncoding": "TextEncoding", "com.apple.provenance": "Provenance",
        ]
        if let k = known[name] { return k }
        for prefix in ["com.apple.metadata:_kMDItem", "com.apple.metadata:kMDItem", "com.apple.metadata:"] where name.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        return name
    }

    private static func describe(name: String, value: [UInt8]) -> (String, FieldKind) {
        if value.starts(with: Array("bplist00".utf8)),
           let plist = try? PropertyListSerialization.propertyList(from: Data(value), format: nil) {
            return (describe(plist), plist is Date ? .date : .text)
        }
        if name == "com.apple.lastuseddate#PS", value.count == 16 {
            let seconds = Double(value.u64(0)), nanos = Double(value.u64(8))
            return (DateText.display(Date(timeIntervalSince1970: seconds + nanos / 1e9)), .date)
        }
        var text = value
        if text.last == 0 { text.removeLast() }
        if let s = String(bytes: text, encoding: .utf8), !s.unicodeScalars.contains(where: { $0.value < 0x20 && $0 != "\t" && $0 != "\n" }) {
            return (s, .text)
        }
        return ("(Binary data \(value.count) bytes)", .binary)
    }

    private static func describe(_ plist: Any) -> String {
        switch plist {
        case let s as String: return s
        case let d as Date: return DateText.display(d)
        case let a as [Any]: return a.map(describe).joined(separator: ", ")
        case let n as NSNumber: return n.stringValue
        case let d as Data: return "(Binary data \(d.count) bytes)"
        case let d as [String: Any]: return d.sorted { $0.key < $1.key }.map { "\($0.key): \(describe($0.value))" }.joined(separator: ", ")
        default: return String(describing: plist)
        }
    }

    // MARK: Writing

    struct SystemEdits {
        var created: Date?
        var modified: timespec?
        var accessed: timespec?
        var removals = Set<String>()

        init(_ changes: Changes = Changes()) throws {
            for (id, value) in changes.edits {
                guard id.group == systemGroup else { throw MetadataError.notEditable(field: id.name) }
                guard let date = DateText.parse(value) else { throw MetadataError.invalidDate(field: id.name) }
                switch id.name {
                case "FileCreateDate": created = date
                case "FileModifyDate": modified = timespec(date)
                case "FileAccessDate": accessed = timespec(date)
                default: throw MetadataError.notEditable(field: id.name)
                }
            }
            for id in changes.deletions {
                guard id.group == xattrGroup else { throw MetadataError.notEditable(field: id.name) }
                if id.name == "all" { removals.formUnion(removable) }
                else if removable.contains(id.name) { removals.insert(id.name) }
                else { throw MetadataError.notEditable(field: label(id.name)) }
            }
        }
    }

    private static func sameTime(_ a: timespec, _ b: timespec) -> Bool {
        a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec
    }

    /// Access records macOS adds when a file is opened do not count as a change (see `FileFingerprint`).
    static func verify(_ url: URL, original: Times, fd: Int32? = nil) throws {
        var st = stat()
        guard (fd.map { fstat($0, &st) } ?? lstat(url.path, &st)) == 0 else { throw posixError(url) }
        let current = fd.map { FileFingerprint(descriptor: $0) } ?? FileFingerprint(url)
        guard let current, current == original.fingerprint else {
            throw MetadataError.writeFailed(file: url.lastPathComponent, code: ESTALE)
        }
    }

    /// Keep the same open descriptor across validation, write, attribute updates and rollback.
    /// No direct write is allowed when coordination failed or the original was changed during staging.
    /// A journaled backup is flushed before the first write, so a crash mid-write is undone on the next
    /// launch (see `CommitJournal`). `beforeWriting` runs once the journal is in place.
    static func commit(_ url: URL, with source: URL?, original: Times, edits: SystemEdits,
                       backupRoots: [URL] = CommitJournal.backupRoots(),
                       beforeWriting: ((CommitJournal) throws -> Void)? = nil) throws {
        try Task.checkCancellation()
        var coordinatorError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinatorError) { target in
            result = Result {
                let fd = open(target.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw posixError(target) }
                defer { close(fd) }
                try verify(target, original: original, fd: fd)
                var saved: [String: [UInt8]] = [:]
                if !edits.removals.isEmpty {
                    var remaining = maxAttributeBytes
                    for name in try xattrNames(target.path) where edits.removals.contains(name) {
                        saved[name] = try xattrValue(target.path, name, remaining: &remaining)
                    }
                }
                let journal = try CommitJournal.begin(
                    target: target, original: original, intendedModified: edits.modified ?? original.modified,
                    removing: saved, source: source, roots: backupRoots)
                var keep = false
                // A failed rollback leaves the journal for recovery on the next launch.
                defer { if keep { journal.release() } else { journal.finish() } }
                let backup = journal.backupURL
                try verify(target, original: original)
                try verify(target, original: original, fd: fd)
                try Task.checkCancellation()
                try beforeWriting?(journal)
                var removed = Set<String>()
                do {
                    if let proposed = journal.proposalURL { try copyContents(of: proposed, into: fd, url: target) }
                    for name in saved.keys {
                        guard fremovexattr(fd, name, 0) == 0 else {
                            throw MetadataError.removeFailed(attribute: label(name), code: errno)
                        }
                        removed.insert(name)
                        guard fgetxattr(fd, name, nil, 0, 0, 0) == -1, errno == ENOATTR else {
                            throw MetadataError.removeFailed(attribute: label(name), code: EIO)
                        }
                    }
                    try restoreTimes(fd, url: target, original: original, edits: edits)
                    var st = stat()
                    guard lstat(target.path, &st) == 0, st.st_dev == original.device, st.st_ino == original.inode else {
                        throw MetadataError.writeFailed(file: target.lastPathComponent, code: ESTALE)
                    }
                    guard DiskFlush.full(fd) else { throw posixError(target) }
                } catch let writeError {
                    do {
                        if source != nil { try copyContents(of: backup, into: fd, url: target) }
                        for name in removed {
                            guard let bytes = saved[name], bytes.withUnsafeBytes({
                                fsetxattr(fd, name, $0.baseAddress, $0.count, 0, 0)
                            }) == 0 else { throw posixError(target) }
                        }
                        try restoreTimes(fd, url: target, original: original, edits: SystemEdits())
                        guard DiskFlush.full(fd) else { throw posixError(target) }
                    } catch {
                        keep = true
                        throw MetadataError.originalKept(path: backup.path, reason: writeError.localizedDescription)
                    }
                    throw writeError
                }
                // The new original is fully flushed. Don't start a rollback here: a failed final flush
                // may already have installed the completion record. Keep the backup and report the error.
                do {
                    try journal.markComplete()
                } catch {
                    keep = true
                    throw MetadataError.originalKept(path: backup.path, reason: error.localizedDescription)
                }
            }
        }
        if let result { return try result.get() }
        if let coordinatorError { throw coordinatorError }
        throw MetadataError.writeFailed(file: url.lastPathComponent, code: EIO)
    }

    static func restoreTimes(_ fd: Int32, url: URL, original: Times, edits: SystemEdits) throws {
        let modified = edits.modified ?? original.modified
        let accessed = edits.accessed ?? original.accessed
        let created = edits.created ?? original.created
        var ts = [accessed, modified]
        var st = stat()
        guard futimens(fd, &ts) == 0, fstat(fd, &st) == 0 else { throw posixError(url) }
        // APFS can move the creation date when the modification date is set earlier.
        if date(st.st_birthtimespec) != created {
            var attrs = attrlist()
            attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attrs.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
            var birth = timespec(created)
            guard fsetattrlist(fd, &attrs, &birth, MemoryLayout<timespec>.size, 0) == 0 else { throw posixError(url) }
        }
        guard fstat(fd, &st) == 0, abs(date(st.st_birthtimespec).timeIntervalSince(created)) < 0.001,
              sameTime(st.st_mtimespec, modified), sameTime(st.st_atimespec, accessed) else {
            throw MetadataError.writeFailed(file: url.lastPathComponent, code: EIO)
        }
    }

    /// The caller flushes the file, once everything else about it is written too.
    static func copyContents(of source: URL, into fd: Int32, url: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let expected = try times(source, requireRegular: true).size
        var total: off_t = 0
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try chunk.withUnsafeBytes { p in
                guard let base = p.baseAddress else { throw MetadataError.unreadable(detail: "Empty file buffer") }
                var done = 0
                while done < p.count {
                    let n = pwrite(fd, base + done, p.count - done, total + off_t(done))
                    guard n > 0 else { throw posixError(url) }
                    done += n
                }
            }
            total += off_t(chunk.count)
        }
        guard expected == total else { throw MetadataError.unreadable(detail: "Incomplete file copy") }
        guard ftruncate(fd, total) == 0 else { throw posixError(url) }
    }

    // MARK: Helpers

    static let maxAttributeListBytes = 64 << 10
    static let maxAttributeBytes = 16 << 20

    static func xattrNames(_ path: String) throws -> [String] {
        let size = listxattr(path, nil, 0, 0)
        guard size >= 0 else { throw MetadataError.unreadable(detail: "Cannot list attributes") }
        guard size <= maxAttributeListBytes else { throw MetadataError.tooLarge(detail: "Extended attribute list") }
        if size == 0 { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buffer, size, 0) == size else {
            throw MetadataError.unreadable(detail: "Attribute list changed")
        }
        return buffer.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    static func xattrValue(_ path: String, _ name: String, remaining: inout Int) throws -> [UInt8] {
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size >= 0 else { throw MetadataError.unreadable(detail: "Cannot read attribute") }
        guard size <= remaining else { throw MetadataError.tooLarge(detail: "Extended attribute") }
        remaining -= size
        var buffer = [UInt8](repeating: 0, count: size)
        guard getxattr(path, name, &buffer, size, 0, 0) == size else {
            throw MetadataError.unreadable(detail: "Attribute changed")
        }
        return buffer
    }

    private static func permissions(_ mode: mode_t) -> String {
        let flags: [(mode_t, Character)] = [
            (S_IRUSR, "r"), (S_IWUSR, "w"), (S_IXUSR, "x"), (S_IRGRP, "r"), (S_IWGRP, "w"), (S_IXGRP, "x"),
            (S_IROTH, "r"), (S_IWOTH, "w"), (S_IXOTH, "x"),
        ]
        return "-" + String(flags.map { mode & $0.0 != 0 ? $0.1 : "-" })
    }

    private static func date(_ t: timespec) -> Date {
        Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1e9)
    }

    private static func timespec(_ d: Date) -> Darwin.timespec {
        let s = d.timeIntervalSince1970.rounded(.down)
        return Darwin.timespec(tv_sec: Int(s), tv_nsec: Int((d.timeIntervalSince1970 - s) * 1e9))
    }

    private static func posixError(_ url: URL) -> Error {
        MetadataError.writeFailed(file: url.lastPathComponent, code: errno)
    }
}
