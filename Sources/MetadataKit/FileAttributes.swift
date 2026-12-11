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
        var changed: Date
        var mode: mode_t
        var size: Int64
    }

    static func times(_ url: URL) throws -> Times {
        var st = stat()
        guard stat(url.path, &st) == 0 else { throw posixError(url) }
        return Times(
            created: date(st.st_birthtimespec), modified: st.st_mtimespec, accessed: st.st_atimespec,
            changed: date(st.st_ctimespec), mode: st.st_mode, size: Int64(st.st_size))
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
            dateField("FileInodeChangeDate", t.changed, editable: false),
            Field(id: FieldID(group: systemGroup, name: "FilePermissions"), value: permissions(t.mode), isEditable: false, isDeletable: false),
        ])
        let attributes = xattrNames(url.path).map { name in
            let (text, kind) = describe(name: name, value: xattrValue(url.path, name) ?? [])
            return Field(id: FieldID(group: xattrGroup, name: name), value: text, isEditable: false, isDeletable: true, kind: kind, label: label(name))
        }
        return [system] + (attributes.isEmpty ? [] : [FieldSection(title: xattrGroup, fields: attributes, isGroupDeletable: true)])
    }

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

    private static func createBackupDirectory() throws -> URL {
        let fm = FileManager.default
        let token = UUID().uuidString
        var roots: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["METADATA_BACKUP_DIR"], !custom.isEmpty {
            roots.append(URL(fileURLWithPath: custom))
        }
        // Kept outside the purgeable temporary folder when writable so a crash mid-write never loses the original.
        if let support = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            roots.append(support.appendingPathComponent("Metadata/Backups"))
        }
        roots.append(fm.temporaryDirectory.appendingPathComponent("MetadataBackups"))

        var lastError: Error?
        for root in roots {
            let dir = root.appendingPathComponent(token)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                lastError = error
            }
        }
        throw lastError ?? MetadataError.unreadable(detail: "Unable to create safety backup directory.")
    }

    /// Replaces the contents of `url` with those of `source` in place, then restores the timestamps.
    static func overwrite(_ url: URL, with source: URL, times: Times) throws {
        let fm = FileManager.default
        let backupDir = try createBackupDirectory()
        let backup = backupDir.appendingPathComponent(url.lastPathComponent)
        try fm.copyItem(at: url, to: backup)

        var coordinatorError: NSError?
        var writeError: Error?
        var keepBackup = false
        var coordinated = false
        func performWrite(into target: URL) {
            do {
                try copyContents(of: source, into: target, times: times)
            } catch {
                writeError = error
                if (try? copyContents(of: backup, into: target, times: times)) == nil {
                    keepBackup = true
                    writeError = MetadataError.originalKept(path: backup.path, reason: error.localizedDescription)
                }
            }
        }
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinatorError) { target in
            coordinated = true
            performWrite(into: target)
        }
        // In restricted CLI sandboxes where filecoordinationd is unreachable, NSFileCoordinator fails
        // before invoking the accessor; fall back to direct backup-guarded overwrite.
        if !coordinated, coordinatorError != nil {
            coordinatorError = nil
            performWrite(into: url)
        }
        if !keepBackup { try? fm.removeItem(at: backupDir) }
        if let error = writeError ?? coordinatorError { throw error }
    }

    private static func copyContents(of source: URL, into url: URL, times: Times) throws {
        let fd = open(url.path, O_WRONLY)
        guard fd >= 0 else { throw posixError(url) }
        defer { close(fd) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var total: off_t = 0
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try chunk.withUnsafeBytes { p in
                var done = 0
                while done < p.count {
                    let n = pwrite(fd, p.baseAddress! + done, p.count - done, total + off_t(done))
                    guard n > 0 else { throw posixError(url) }
                    done += n
                }
            }
            total += off_t(chunk.count)
        }
        guard ftruncate(fd, total) == 0, fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw posixError(url) }
        var ts = [times.accessed, times.modified]
        guard futimens(fd, &ts) == 0 else { throw posixError(url) }
    }

    /// Applies edits to the System dates and removals of extended attributes.
    static func apply(_ changes: Changes, to url: URL, original: Times) throws {
        let fm = FileManager.default
        for id in changes.deletions where id.group == xattrGroup {
            let names = id.name == "all" ? xattrNames(url.path) : [id.name]
            for name in names where removexattr(url.path, name, 0) != 0 && errno != ENOATTR {
                throw MetadataError.removeFailed(attribute: label(name), code: errno)
            }
        }

        var accessed = original.accessed, modified = original.modified
        var created: Date?
        var setTimes = false
        for (id, value) in changes.edits where id.group == systemGroup {
            guard let d = DateText.parse(value) else { throw MetadataError.invalidDate(field: id.name) }
            switch id.name {
            case "FileCreateDate": created = d
            case "FileModifyDate": modified = timespec(d); setTimes = true
            case "FileAccessDate": accessed = timespec(d); setTimes = true
            default: throw MetadataError.notEditable(field: id.name)
            }
        }
        // APFS pulls the creation date back when the modification date is set earlier than it,
        // so the creation date goes last.
        if setTimes {
            var ts = [accessed, modified]
            guard utimensat(AT_FDCWD, url.path, &ts, 0) == 0 else { throw posixError(url) }
        }
        if let created { try fm.setAttributes([.creationDate: created], ofItemAtPath: url.path) }
    }

    // MARK: Helpers

    static func xattrNames(_ path: String) -> [String] {
        let size = listxattr(path, nil, 0, 0)
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buffer, size, 0) == size else { return [] }
        return buffer.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    private static func xattrValue(_ path: String, _ name: String) -> [UInt8]? {
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard getxattr(path, name, &buffer, size, 0, 0) == size else { return nil }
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
