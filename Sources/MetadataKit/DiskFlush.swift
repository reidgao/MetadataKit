import Darwin

/// Puts what was written to a file on permanent storage.
enum DiskFlush {
    enum Step { case handOver, full }

    #if DEBUG
    /// Lets a test look at the disk at each step of a save.
    @TaskLocal static var observer: (@Sendable (Step, Int32) -> Void)?
    #endif

    /// Hands the file's data to the drive, whose cache may still hold it when the power fails.
    /// The next `full` flush on the same device makes it permanent.
    static func handOver(_ fd: Int32) -> Bool {
        observe(.handOver, fd)
        return fsync(fd) == 0
    }

    /// A full flush orders earlier writes to this device, including those to other files. Avoid paying for
    /// one between writes whose order does not matter. On volumes without F_FULLFSYNC, fsync is best effort.
    ///
    /// Not every volume can flush a folder. `alternative` is a file on the same volume to flush in its place.
    static func full(_ fd: Int32, or alternative: Int32? = nil) -> Bool {
        observe(.full, fd)
        if fcntl(fd, F_FULLFSYNC) == 0 { return true }
        // Never turn a real write error into success by flushing a different file.
        guard unsupported else { return false }
        guard let alternative else { return fsync(fd) == 0 }
        guard fsync(fd) == 0 || unsupported else { return false }
        return fcntl(alternative, F_FULLFSYNC) == 0 || (unsupported && fsync(alternative) == 0)
    }

    private static var unsupported: Bool {
        switch errno {
        case EINVAL, ENOTSUP, EOPNOTSUPP, ENOTTY, EISDIR: true
        default: false
        }
    }

    private static func observe(_ step: Step, _ fd: Int32) {
        #if DEBUG
        observer?(step, fd)
        #endif
    }
}
