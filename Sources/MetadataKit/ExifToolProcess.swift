import Foundation

/// One long-lived Perl process running ExifTool, fed commands through its standard input.
///
/// Starting Perl and compiling ExifTool costs a few hundred milliseconds, and opening or saving a file
/// runs several commands. They share a process that stays up while it is in use and exits after a short
/// idle period. Commands run one at a time, on the process's own queue.
final class ExifToolProcess: @unchecked Sendable {
    struct Output: Sendable {
        var out: Data
        var err: Data
        var status: Int32
    }

    private struct Running {
        let process: Process
        let input: FileHandle
        let output: FileHandle
        let errors: FileHandle
    }

    static let readLimit = 4 << 20
    private static let idleLifetime: TimeInterval = 30

    /// The system Perl that runs ExifTool.
    static let perl = URL(fileURLWithPath: "/usr/bin/perl")

    /// The whole environment Perl runs with. Nothing is inherited, so `PERL5OPT`, `PERL5LIB`, `PERLLIB`,
    /// `PERL5DB`, `EXIFTOOL_HOME` and the like cannot load code into ExifTool or change how it behaves.
    /// `HOME` is an empty folder only root can write to, so no user configuration file can be found there.
    /// `TZ` is the one value passed through: it is data, not code, and keeps local times consistent with
    /// the calling process.
    static let environment: [String: String] = {
        var environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/var/empty",
            "LANG": "C.UTF-8",
            "LC_ALL": "C.UTF-8",
        ]
        if let zone = ProcessInfo.processInfo.environment["TZ"], !zone.isEmpty {
            environment["TZ"] = zone
        }
        return environment
    }()

    /// Arguments of a long-lived worker. `-config ""` disables `.ExifTool_config` (in the home folder or next
    /// to the script); the exiftool script honours it only as its very first argument.
    static func workerArguments(script: URL) -> [String] {
        [script.path, "-config", "", "-stay_open", "True", "-@", "-"]
    }

    /// Arguments of the process that answers which tags ExifTool can write.
    static func checkerArguments(script: URL) -> [String] {
        ["-I", script.deletingLastPathComponent().appendingPathComponent("lib").path, "-e", checker]
    }

    /// Runs ExifTool's own validation, without a file, in the same exchange a `-stay_open` worker uses. Each
    /// argument is a "Group:Tag" pair, printed back when it can be written; `-listw` prints every writable name.
    /// `configFile = ''` must be set before the module loads, or it reads `.ExifTool_config`.
    private static let checker = #"""
        BEGIN { $Image::ExifTool::configFile = '' }
        use Image::ExifTool;
        $| = 1;
        my @asked;
        while (defined(my $line = <STDIN>)) {
            chomp $line;
            $line =~ s/^#\[CSTR\]//;
            if ($line eq '-echo4') { <STDIN>; next }
            if ($line !~ /^-execute(\d+)$/) { push @asked, $line; next }
            my $id = $1;
            my $et = Image::ExifTool->new;
            my @answer;
            for my $ask (@asked) {
                if ($ask eq '-listw') { push @answer, Image::ExifTool::GetWritableTags(); next }
                my ($accepted) = $et->SetNewValue($ask);
                push @answer, $ask if $accepted;
            }
            @asked = ();
            print map({ "$_\n" } @answer), "{ready$id}\n";
            print STDERR "{status$id:0}\n";
        }
        """#

    private static let newline = UInt8(ascii: "\n")

    private let arguments: [String]
    private let queue = DispatchQueue(label: "MetadataKit.ExifToolProcess")
    private let activeLock = NSLock()
    // Protected by `activeLock` so task cancellation can immediately interrupt a slow read-only scan.
    private var activeCommandID: UInt64 = 0
    private var activeProcess: Process?
    private var nextCommandID: UInt64 = 0
    // Touched only on `queue`.
    private var running: Running?
    private var idleShutdown: DispatchWorkItem?

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    /// - Parameter arguments: `workerArguments` or `checkerArguments`.
    init(arguments: [String]) {
        self.arguments = arguments
    }

    deinit {
        if let running { Self.end(running) }
    }

    /// Whether the process is up, so a command would start at once. Meant for between commands: it waits for
    /// a running one.
    var isRunning: Bool { queue.sync { running?.process.isRunning == true } }

    /// Runs one ExifTool command. When `cancellable` is `true` (used for read-only batch scans),
    /// cancelling the enclosing Swift `Task` immediately terminates the child Perl process so switching
    /// folders or clicking Pause/Stop frees the disk and worker pool within milliseconds.
    /// Mutating write commands always pass `cancellable: false` so in-flight writes are never interrupted.
    func run(_ arguments: [String], cancellable: Bool = false, outputLimit: Int? = ExifToolProcess.readLimit) async throws -> Output {
        if !cancellable {
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try self.exchange(arguments, outputLimit: outputLimit) }) }
            }
        }

        if Task.isCancelled {
            throw CancellationError()
        }

        let flag = CancellationFlag()
        let commandID = allocateCommandID()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if flag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result {
                        try self.exchange(arguments, outputLimit: outputLimit, commandID: commandID, cancellationFlag: flag)
                    })
                }
            }
        } onCancel: {
            flag.cancel()
            self.interruptCommand(id: commandID)
        }
    }

    private func allocateCommandID() -> UInt64 {
        activeLock.lock()
        defer { activeLock.unlock() }
        nextCommandID &+= 1
        if nextCommandID == 0 { nextCommandID = 1 }
        return nextCommandID
    }

    private func interruptCommand(id: UInt64) {
        // Hold the lock until termination has been requested. The queue must not hand
        // this process to the next (possibly mutating) command in the meantime.
        activeLock.lock()
        defer { activeLock.unlock() }
        guard activeCommandID == id, let proc = activeProcess else { return }
        if proc.isRunning { proc.terminate() }
    }

    /// Sends one command and reads its answer. ExifTool marks the end of each stream itself: `-echo4`
    /// prints the exit status on standard error, then `-execute<id>` prints `{ready<id>}` on standard output.
    private func exchange(
        _ arguments: [String],
        outputLimit: Int?,
        commandID: UInt64? = nil,
        cancellationFlag: CancellationFlag? = nil
    ) throws -> Output {
        idleShutdown?.cancel()
        defer { scheduleIdleShutdown() }

        if cancellationFlag?.isCancelled == true {
            throw CancellationError()
        }

        let live = try liveProcess()
        if let commandID {
            activeLock.lock()
            activeCommandID = commandID
            activeProcess = live.process
            activeLock.unlock()

            // Re-check cancellation after publishing active handles so an `onCancel` that raced right before
            // registration still aborts immediately without starting disk I/O.
            if cancellationFlag?.isCancelled == true {
                clearActiveCommand(id: commandID)
                stop()
                throw CancellationError()
            }
        }
        defer {
            if let commandID {
                clearActiveCommand(id: commandID)
            }
        }

        // Binary payloads can include predictable ready markers, even at a pipe boundary.
        let id = UInt64.random(in: 1 ... .max)
        let lines = arguments + ["-echo4", "{status\(id):${status}}", "-execute\(id)"]
        do {
            try live.input.write(contentsOf: Data(lines.map(Self.argumentLine).joined().utf8))
        } catch {
            stop()
            if cancellationFlag?.isCancelled == true {
                throw CancellationError()
            }
            throw MetadataError.exiftool("ExifTool could not be reached: \(error.localizedDescription)")
        }

        let ready = Data("{ready\(id)}\n".utf8)
        let statusPrefix = Data("{status\(id):".utf8)
        // Both pipes are drained at once, so a long answer on one cannot stall behind the other.
        nonisolated(unsafe) var errors: Data?
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errors = Self.read(live.errors, process: live.process, limit: outputLimit == nil ? nil : 256 << 10) {
                Self.statusMark(in: $0, prefix: statusPrefix) != nil
            }
            group.leave()
        }
        let output = Self.read(live.output, process: live.process, limit: outputLimit.map { $0 + ready.count }) {
            $0.suffix(ready.count) == ready
        }
        group.wait()

        if let commandID { clearActiveCommand(id: commandID) }
        if cancellationFlag?.isCancelled == true {
            stop()
            throw CancellationError()
        }

        guard var outData = output, let errData = errors else {
            stop()
            throw MetadataError.tooLarge(detail: "ExifTool response")
        }
        guard outData.suffix(ready.count) == ready, let mark = Self.statusMark(in: errData, prefix: statusPrefix) else {
            stop()
            let said = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw MetadataError.exiftool(said.isEmpty ? "ExifTool stopped before finishing the command." : said)
        }
        outData.removeLast(ready.count)
        return Output(out: outData, err: errData.subdata(in: 0..<mark.start), status: mark.status)
    }

    private func clearActiveCommand(id: UInt64) {
        activeLock.lock()
        if activeCommandID == id {
            activeCommandID = 0
            activeProcess = nil
        }
        activeLock.unlock()
    }

    private func liveProcess() throws -> Running {
        if let running, running.process.isRunning { return running }
        stop()
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = Self.perl
        process.arguments = arguments
        process.environment = Self.environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Writing to a process that has exited must fail with an error instead of raising SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let started = Running(
            process: process, input: input.fileHandleForWriting,
            output: output.fileHandleForReading, errors: errors.fileHandleForReading)
        running = started
        return started
    }

    private func stop() {
        guard let stopping = running else { return }
        running = nil
        Self.end(stopping)
    }

    /// Closing its input ends `-stay_open`; terminating covers a process that is stuck.
    private static func end(_ running: Running) {
        try? running.input.close()
        if running.process.isRunning { running.process.terminate() }
    }

    private func scheduleIdleShutdown() {
        let item = DispatchWorkItem { [weak self] in self?.stop() }
        idleShutdown = item
        queue.asyncAfter(deadline: .now() + Self.idleLifetime, execute: item)
    }

    /// One argument as a line of ExifTool's argument file. The `#[CSTR]` form takes the rest of the line
    /// literally (no trimming, no comment or `=` handling) apart from C escapes, which carry line breaks.
    static func argumentLine(_ argument: String) -> String {
        let escaped = argument
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "#[CSTR]\(escaped)\n"
    }

    /// Reads until `isComplete` accepts what has arrived, or the stream ends.
    /// Uses direct POSIX `read` into a reusable 64 KB buffer to avoid per-chunk Objective-C allocations.
    private static func read(_ handle: FileHandle, process: Process, limit: Int?, until isComplete: (Data) -> Bool) -> Data? {
        let fd = handle.fileDescriptor
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var scratch = [UInt8](repeating: 0, count: 65_536)
        while !isComplete(buffer) {
            let n = Darwin.read(fd, &scratch, scratch.count)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            // Stop the producer immediately. Waiting for the other pipe first would
            // deadlock if the child were still writing to this one.
            if let limit, n > limit - buffer.count {
                if process.isRunning { process.terminate() }
                return nil
            }
            buffer.append(scratch, count: n)
        }
        return buffer
    }

    /// The closing `{status<id>:<code>}` line of a command's standard error: where it starts, and the code.
    private static func statusMark(in data: Data, prefix: Data) -> (start: Int, status: Int32)? {
        guard data.last == newline, let found = data.range(of: prefix, options: .backwards) else { return nil }
        let tail = String(decoding: data[found.upperBound...], as: UTF8.self)
        guard tail.hasSuffix("}\n"), let status = Int32(tail.dropLast(2)) else { return nil }
        return (found.lowerBound, status)
    }
}
