import Foundation

/// One long-lived ExifTool process (`-stay_open`), fed commands through its standard input.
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

    private static let idleLifetime: TimeInterval = 30
    private static let newline = UInt8(ascii: "\n")

    private let script: URL
    private let queue = DispatchQueue(label: "MetadataKit.ExifToolProcess")
    // Touched only on `queue`.
    private var running: Running?
    private var sequence = 0
    private var idleShutdown: DispatchWorkItem?

    init(script: URL) {
        self.script = script
    }

    deinit {
        if let running { Self.end(running) }
    }

    func run(_ arguments: [String]) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.exchange(arguments) }) }
        }
    }

    /// Sends one command and reads its answer. ExifTool marks the end of each stream itself: `-echo4`
    /// prints the exit status on standard error, then `-execute<id>` prints `{ready<id>}` on standard output.
    private func exchange(_ arguments: [String]) throws -> Output {
        idleShutdown?.cancel()
        defer { scheduleIdleShutdown() }

        let live = try liveProcess()
        sequence += 1
        let id = sequence
        let lines = arguments + ["-echo4", "{status\(id):${status}}", "-execute\(id)"]
        do {
            try live.input.write(contentsOf: Data(lines.map(Self.argumentLine).joined().utf8))
        } catch {
            stop()
            throw MetadataError.exiftool("ExifTool could not be reached: \(error.localizedDescription)")
        }

        let ready = Data("{ready\(id)}\n".utf8)
        let statusPrefix = Data("{status\(id):".utf8)
        // Both pipes are drained at once, so a long answer on one cannot stall behind the other.
        nonisolated(unsafe) var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData = Self.read(live.errors) { Self.statusMark(in: $0, prefix: statusPrefix) != nil }
            group.leave()
        }
        let outData = Self.read(live.output) { $0.suffix(ready.count) == ready }
        group.wait()

        guard outData.suffix(ready.count) == ready, let mark = Self.statusMark(in: errData, prefix: statusPrefix) else {
            stop()
            let said = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw MetadataError.exiftool(said.isEmpty ? "ExifTool stopped before finishing the command." : said)
        }
        return Output(out: Data(outData.dropLast(ready.count)), err: errData.subdata(in: 0..<mark.start), status: mark.status)
    }

    private func liveProcess() throws -> Running {
        if let running, running.process.isRunning { return running }
        stop()
        let process = Process()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [script.path, "-stay_open", "True", "-@", "-"]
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
    private static func read(_ handle: FileHandle, until isComplete: (Data) -> Bool) -> Data {
        var buffer = Data()
        while !isComplete(buffer) {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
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
