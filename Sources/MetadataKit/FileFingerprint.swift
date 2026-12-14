import CryptoKit
import Darwin
import Foundation

/// Identifies one version of a regular file: its identity, size, dates, contents and the extended
/// attributes that describe it. Two fingerprints are equal only when nothing a reader of the file
/// could see has changed.
///
/// The inode change time is not used where the volume counts data writes (APFS, HFS+). macOS writes
/// access records into extended attributes whenever a file is dragged into an app, opened, or shown in
/// Recents, and each write moves the change time although the file itself is untouched. The data
/// generation count only moves when the contents are written, so an edit that restores the
/// modification date or keeps the size is still caught. Other volumes keep the change time.
public struct FileFingerprint: Hashable, Sendable {
    public let token: String

    /// Access records the system keeps for every file it hands to an app. They say who opened the
    /// file and when, never what it contains, and they change without anyone editing the file.
    static let accessRecords: Set<String> = [
        "com.apple.macl", "com.apple.lastuseddate#PS", "com.apple.quarantine", "com.apple.provenance",
        "com.apple.cscachefs",
    ]

    /// Resource forks can be large. Their length is enough to notice a replacement.
    private static let sizedOnly: Set<String> = ["com.apple.ResourceFork"]

    private enum Source {
        case path(String, follow: Bool)
        case descriptor(Int32)
    }

    public init?(_ url: URL, followingSymlinks: Bool = false) {
        self.init(.path(url.path, follow: followingSymlinks))
    }

    /// Reads the file an open descriptor refers to, so a rename cannot swap it during a check.
    init?(descriptor: Int32) {
        self.init(.descriptor(descriptor))
    }

    private init?(_ source: Source) {
        var st = stat()
        let status: Int32 = switch source {
        case let .path(path, follow): follow ? stat(path, &st) : lstat(path, &st)
        case let .descriptor(fd): fstat(fd, &st)
        }
        guard status == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        let changeTime = "c\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)"
        let contents = Self.dataGeneration(source).map { "g\($0)" } ?? changeTime
        let parts = [
            "\(st.st_dev)", "\(st.st_ino)", "\(st.st_size)",
            "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)",
            "\(st.st_birthtimespec.tv_sec).\(st.st_birthtimespec.tv_nsec)",
            contents, Self.attributeDigest(source) ?? changeTime,
        ]
        token = parts.joined(separator: "/")
    }

    // MARK: Contents

    /// `ATTR_CMN_GEN_COUNT` with the returned-attributes header, so an unsupported volume is told
    /// apart from a count of zero.
    private struct GenerationBuffer {
        var length: UInt32 = 0
        var returned = attribute_set_t()
        var generation: UInt32 = 0
    }

    private static func dataGeneration(_ source: Source) -> UInt32? {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_GEN_COUNT)
        var buffer = GenerationBuffer()
        let size = MemoryLayout<GenerationBuffer>.size
        let status: Int32 = switch source {
        case let .path(path, follow):
            getattrlist(path, &request, &buffer, size,
                        UInt32(FSOPT_ATTR_CMN_EXTENDED | (follow ? 0 : FSOPT_NOFOLLOW)))
        case let .descriptor(fd):
            fgetattrlist(fd, &request, &buffer, size, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0, buffer.returned.commonattr & attrgroup_t(ATTR_CMN_GEN_COUNT) != 0,
              buffer.generation != 0 else { return nil }
        return buffer.generation
    }

    // MARK: Extended attributes

    /// Nil when the attribute list cannot be read; the caller then keeps the stricter change time.
    private static func attributeDigest(_ source: Source) -> String? {
        var hasher = SHA256()
        func feed(_ bytes: some Sequence<UInt8>) { hasher.update(data: Array(bytes)) }
        func feed(number: Int) { withUnsafeBytes(of: Int64(number).littleEndian) { hasher.update(bufferPointer: $0) } }
        guard let names = attributeNames(source) else { return nil }
        for name in names.sorted() where !accessRecords.contains(name) {
            feed(name.utf8)
            feed([0])
            switch attributeValue(source, name, sizeOnly: sizedOnly.contains(name)) {
            case let .bytes(value): feed(number: value.count); feed(value)
            case let .unreadable(code): feed(number: -Int(code))
            }
        }
        return "x" + hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Nil only when the list itself cannot be read; a volume without attributes reports none.
    private static func attributeNames(_ source: Source) -> [String]? {
        func list(_ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int {
            switch source {
            case let .path(path, follow): listxattr(path, buffer, size, follow ? 0 : XATTR_NOFOLLOW)
            case let .descriptor(fd): flistxattr(fd, buffer, size, 0)
            }
        }
        for _ in 0..<3 {
            let size = list(nil, 0)
            if size < 0 { return errno == ENOTSUP ? [] : nil }
            if size == 0 { return [] }
            var buffer = [CChar](repeating: 0, count: size)
            let read = list(&buffer, size)
            guard read >= 0 else { if errno == ERANGE { continue }; return nil }
            return buffer.prefix(read).split(separator: 0).map {
                String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        return nil
    }

    private enum AttributeValue {
        case bytes([UInt8])
        case unreadable(Int32)
    }

    private static func attributeValue(_ source: Source, _ name: String, sizeOnly: Bool) -> AttributeValue {
        func get(_ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int {
            switch source {
            case let .path(path, follow): getxattr(path, name, buffer, size, 0, follow ? 0 : XATTR_NOFOLLOW)
            case let .descriptor(fd): fgetxattr(fd, name, buffer, size, 0, 0)
            }
        }
        let size = get(nil, 0)
        guard size >= 0 else { return .unreadable(errno) }
        if sizeOnly { return .bytes(withUnsafeBytes(of: Int64(size).littleEndian) { Array($0) }) }
        var value = [UInt8](repeating: 0, count: size)
        let read = value.withUnsafeMutableBytes { get($0.baseAddress, size) }
        guard read >= 0 else { return .unreadable(errno) }
        return .bytes(Array(value.prefix(read)))
    }
}
