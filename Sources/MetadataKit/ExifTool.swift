import Foundation

/// Runs the bundled ExifTool (a Perl script) for every format it can read and write.
public actor ExifTool {
    private typealias Output = ExifToolProcess.Output

    /// Default parallel `-stay_open` Perl worker count scaled to this Mac's CPU core count.
    public static let maxParallelWorkers: Int = min(16, max(4, ProcessInfo.processInfo.activeProcessorCount - 2))

    /// Maximum recommended worker count for this Mac (100% hardware capacity, capped safely at 32).
    public static let hardwareMaxWorkers: Int = max(4, min(32, ProcessInfo.processInfo.activeProcessorCount))

    private let script: URL
    private var maxProcesses: Int
    /// Long-lived ExifTool processes waiting for a command, the most recently used one last.
    private var idle: [ExifToolProcess] = []
    /// How many exist: idle, running a command, or still starting.
    private var processCount = 0
    private var starting = 0
    private static let startsAtOnce = 4
    /// Commands waiting for a process, oldest first.
    private var waiting: [CheckedContinuation<ExifToolProcess, Never>] = []

    /// Answers which tags can be written. It is apart from the workers, so a long read never delays it.
    private let checker: ExifToolProcess
    private var checkerIsStarting = false
    private var writableNames: Set<String>?
    private var sortedWritableNames: [String]?
    private var listing: Task<Set<String>, Error>?
    /// Whether ExifTool accepts "Group:Tag" (or "Group:all" for removing a group) for writing, by pair.
    private var writablePairs: [String: Bool] = [:]
    private var check: Task<Void, Error>?
    /// Pairs a save accepted but left in a particular file, by file path.
    private var rejected: [String: Set<String>] = [:]

    public init(script: URL, maxProcesses: Int = ExifTool.maxParallelWorkers) {
        self.script = script
        self.maxProcesses = max(1, min(64, maxProcesses))
        checker = ExifToolProcess(arguments: ExifToolProcess.checkerArguments(script: script))
    }

    /// Current runtime maximum number of parallel `-stay_open` ExifTool workers.
    public func currentMaxProcesses() -> Int {
        maxProcesses
    }

    /// Dynamically updates the maximum number of parallel `-stay_open` ExifTool workers at runtime.
    /// Excess idle workers are shut down immediately; busy excess workers exit once their current command finishes.
    public func setMaxProcesses(_ limit: Int) {
        maxProcesses = max(1, min(64, limit))
        let excess = min(idle.count, max(0, processCount - maxProcesses))
        idle.removeFirst(excess)
        processCount -= excess
        startNeeded()
    }

    /// Starts the two processes a first read needs. Starting Perl takes up to a second, so callers that can tell
    /// that a read is coming save this time. Processes that nothing uses exit by themselves.
    public func prepare() {
        removeExited()
        if processCount == 0 { startProcess() }
    }

    /// The version of the ExifTool this instance runs, as ExifTool reports it (for example "13.65").
    public func version() async throws -> String {
        let result = try await run(["-ver"])
        return String(decoding: result.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// System tags are read natively (see FileAttributes), so ExifTool's copies are dropped.
    static let hiddenGroups: Set<String> = ["ExifTool", "SourceFile", "System"]
    static let trailingGroups: Set<String> = ["File", "Composite"]
    private static let lockedGroups: Set<String> = ["Composite", "ZIP"]

    /// Groups that describe how the image itself is encoded (colour profile, colour transform,
    /// multi-picture layout). They stay read-only so removing metadata cannot alter the picture.
    static func isStructural(_ group: String) -> Bool {
        ["ICC", "Adobe", "JFIF", "JFXX", "MPF", "MPImage"].contains { group.hasPrefix($0) }
    }

    /// Containers that use smaller chunks when scheduling batch scans.
    public static let videoContainerExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m4a", "mkv", "avi", "webm", "3gp", "3g2", "mts", "m2ts", "ts",
    ]

    private static let common = ["-api", "LargeFileSupport=1", "-charset", "filename=UTF8"]

    /// Unknown tags can contain identifiers. Skip only the raw QuickTime media payload.
    private static func readArguments(fastScan: Bool = false) -> [String] {
        var args = common + ["-json", "-G1:4", "-a", "-sep", ", ", "-u", "--QuickTime:MediaData"]
        if fastScan { args.append("-fast") }
        return args
    }

    private struct RawEntry: Sendable {
        let id: FieldID
        let value: String
        let candidate: Bool
    }

    /// Parses one ExifTool JSON object off-actor so multiple workers parse in true CPU parallelism.
    private nonisolated static func parseObjectEntries(
        _ pairs: [(key: String, value: String)],
        writableTagNames: Set<String>
    ) -> [RawEntry] {
        var entries: [RawEntry] = []
        entries.reserveCapacity(pairs.count)
        // ExifTool numbers copies per tag name across all groups; count them per group instead.
        var seen: [String: Int] = [:]
        for (key, value) in pairs {
            let parts = key.split(separator: ":").map(String.init)
            guard parts.count >= 2, let group = parts.first, let name = parts.last else { continue }
            if Self.hiddenGroups.contains(group) { continue }
            let copy = seen["\(group):\(name)", default: 0]
            seen["\(group):\(name)"] = copy + 1
            let candidate = copy == 0 && writableTagNames.contains(name) && !Self.lockedGroups.contains(group) && !Self.isStructural(group)
                && (group != "File" || name == "Comment")
            entries.append(RawEntry(id: FieldID(group: group, name: name, copy: copy), value: Self.displayValue(value), candidate: candidate))
        }
        return entries
    }

    private nonisolated static func buildFields(
        from entries: [RawEntry],
        acceptedPairs: Set<String>,
        rejectedPairs: Set<String>
    ) -> [Field] {
        entries.map { e in
            let pair = "\(e.id.group):\(e.id.name)"
            let canWrite = e.candidate && acceptedPairs.contains(pair) && !rejectedPairs.contains(pair)
            var field = Field(id: e.id, value: e.value, isEditable: canWrite, isDeletable: canWrite)
            if field.kind == .binary { field.isEditable = false }
            return field
        }
    }

    /// Warnings about derived values or corrected offsets do not invalidate the read.
    /// Actual damage and unsupported structures are not a successful privacy inspection.
    static func permitsInspection(warning: String) -> Bool {
        let text = warning.lowercased()
        if text.hasPrefix("iptcdigest is not current.") { return true }
        guard text.hasPrefix("[minor]") else { return false }
        return !["corrupt", "truncated", "malformed", "unsupported", "unreadable", "failed",
                 "error", "invalid", "bad offset", "bad format", "bad directory"].contains(where: text.contains)
    }

    private static func checkedObject(_ output: Output, ext: String, strict: Bool) throws -> [(key: String, value: String)] {
        guard output.status == 0, !output.out.isEmpty else {
            throw problems(output.err).joined(separator: "\n").nonEmpty.map(MetadataError.exiftool)
                ?? MetadataError.unreadable(detail: "ExifTool could not read the file")
        }
        let objects = try OrderedJSON.parseObjects(output.out)
        guard objects.count == 1, let object = objects.first, !object.isEmpty,
              !object.contains(where: { $0.key.hasPrefix("ExifTool:") && $0.key.hasSuffix(":Error") }) else {
            throw MetadataError.unreadable(detail: "Incomplete ExifTool response")
        }
        if strict {
            let warnings = object.filter { $0.key.hasPrefix("ExifTool:") && $0.key.hasSuffix(":Warning") }.map(\.value)
            guard warnings.allSatisfy({ permitsInspection(warning: $0) }), problems(output.err).isEmpty,
                  let type = object.first(where: { $0.key == "File:FileType" })?.value, !type.isEmpty else {
                throw MetadataError.unreadable(detail: "Incomplete metadata inspection")
            }
            let expected = ["jpg": "JPEG", "jpeg": "JPEG", "png": "PNG", "pdf": "PDF", "xmp": "XMP"]
            if let required = expected[ext], type != required {
                throw MetadataError.malformed(detail: "Detected file type does not match extension")
            }
        }
        return object
    }

    func read(_ url: URL, strict: Bool = false, fastScan: Bool = false) async throws -> [Field] {
        async let names = tagNames()
        let result = try await run(Self.readArguments(fastScan: fastScan) + [url.path], cancellable: true)
        return try await fields(result, for: url, strict: strict, names: names)
    }

    private func fields(_ result: Output, for url: URL, strict: Bool, names: Set<String>) async throws -> [Field] {
        let parsed = try await Task.detached(priority: .userInitiated) {
            let first = try Self.checkedObject(result, ext: url.pathExtension.lowercased(), strict: strict)
            return Self.parseObjectEntries(first, writableTagNames: names)
        }.value
        // A writable tag name is not writable in every group (a second IPTC block, a vendor trailer…).
        let accepted = try await writable(parsed.filter(\.candidate).map { "\($0.id.group):\($0.id.name)" })
        return Self.buildFields(from: parsed, acceptedPairs: accepted, rejectedPairs: rejections(for: url))
    }

    /// Reads metadata for a chunk of files in ONE single `-stay_open` ExifTool IPC call, parsing JSON
    /// off-actor and isolating any unreadable file via single-file fallback so one bad file never breaks a batch.
    /// Supports immediate task cancellation so pausing or switching folders releases disk I/O and workers right away.
    func readBatch(_ urls: [URL], fastScan: Bool = false, readOnly: Bool = false) async -> [URL: Result<[Field], Error>] {
        guard !urls.isEmpty, !Task.isCancelled else { return [:] }
        if urls.count == 1 {
            return await readIndividually(urls, fastScan: fastScan, readOnly: readOnly)
        }

        let names: Set<String>
        let output: Output
        do {
            async let writableNames: Set<String> = readOnly ? [] : tagNames()
            output = try await run(Self.readArguments(fastScan: fastScan) + urls.map(\.path), cancellable: true)
            names = try await writableNames
        } catch is CancellationError {
            return [:]
        } catch {
            if Task.isCancelled { return [:] }
            return await readIndividually(urls, fastScan: fastScan, readOnly: readOnly)
        }

        if Task.isCancelled { return [:] }

        // Parse JSON and match each returned object to its requested URL off-actor for full multicore throughput.
        let parsedBatch: (matched: [URL: [RawEntry]], allCandidates: Set<String>, missing: [URL]) = await Task.detached(priority: .utility) {
            var byPath: [String: URL] = [:]
            var byStandardPath: [String: URL] = [:]
            for url in urls {
                byPath[url.path] = url
                byStandardPath[url.standardizedFileURL.path] = url
            }

            let objects = (try? OrderedJSON.parseObjects(output.out)) ?? []
            var matched: [URL: [RawEntry]] = [:]
            var allCandidates: Set<String> = []

            for obj in objects {
                if Task.isCancelled { break }
                guard let sourcePath = obj.first(where: { $0.key == "SourceFile" })?.value else { continue }
                let targetURL = byPath[sourcePath] ?? byStandardPath[URL(fileURLWithPath: sourcePath).standardizedFileURL.path]
                guard let targetURL else { continue }
                // If ExifTool reported a fatal read error on this entry, let the single-file fallback produce the exact error.
                if obj.contains(where: { $0.key == "ExifTool:Error" }) { continue }

                let entries = Self.parseObjectEntries(obj, writableTagNames: names)
                matched[targetURL] = entries
                for entry in entries where entry.candidate {
                    allCandidates.insert("\(entry.id.group):\(entry.id.name)")
                }
            }

            let missing = urls.filter { matched[$0] == nil }
            return (matched, allCandidates, missing)
        }.value

        if Task.isCancelled { return [:] }

        let accepted: Set<String>
        do {
            accepted = try await writable(Array(parsedBatch.allCandidates))
        } catch is CancellationError {
            return [:]
        } catch {
            if Task.isCancelled { return [:] }
            var results: [URL: Result<[Field], Error>] = [:]
            for url in urls { results[url] = .failure(error) }
            return results
        }

        if Task.isCancelled { return [:] }

        let rejectedByURL = rejections(for: Array(parsedBatch.matched.keys))
        var results: [URL: Result<[Field], Error>] = await Task.detached(priority: .utility) {
            var built: [URL: Result<[Field], Error>] = [:]
            built.reserveCapacity(urls.count)
            for (url, entries) in parsedBatch.matched {
                let fields = Self.buildFields(from: entries, acceptedPairs: accepted, rejectedPairs: rejectedByURL[url] ?? [])
                built[url] = .success(fields)
            }
            return built
        }.value

        if !parsedBatch.missing.isEmpty {
            let retries = await readIndividually(parsedBatch.missing, fastScan: fastScan, readOnly: readOnly,
                                                 remaining: ExifToolProcess.readLimit - output.out.count)
            results.merge(retries) { current, _ in current }
        }
        return results
    }

    /// Keep successful retries within one chunk's budget. Otherwise falling back
    /// to individual reads could retain a full response for every file at once.
    private func readIndividually(
        _ urls: [URL], fastScan: Bool, readOnly: Bool, remaining: Int = ExifToolProcess.readLimit
    ) async -> [URL: Result<[Field], Error>] {
        var available = remaining
        var results: [URL: Result<[Field], Error>] = [:]
        for url in urls {
            if Task.isCancelled { return [:] }
            do {
                guard available > 0 else { throw MetadataError.tooLarge(detail: "ExifTool batch") }
                async let names: Set<String> = readOnly ? [] : tagNames()
                let output = try await run(Self.readArguments(fastScan: fastScan) + [url.path],
                                           cancellable: true, outputLimit: available)
                let parsed = try await fields(output, for: url, strict: false, names: names)
                available -= output.out.count
                results[url] = .success(parsed)
            } catch is CancellationError {
                return [:]
            } catch {
                results[url] = .failure(error)
            }
        }
        return results
    }

    /// The "Group:Tag" pairs ExifTool accepts for writing, checked with its own validation and no file.
    func writable(_ pairs: [String]) async throws -> Set<String> {
        while pairs.contains(where: { writablePairs[$0] == nil }) {
            // Files read together mostly need the same answers, so the running check comes first.
            if let check {
                _ = await check.result
                continue
            }
            let unknown = Array(Set(pairs.filter { writablePairs[$0] == nil }))
            let task = Task {
                defer { check = nil }
                let accepted = Set(try await ask(unknown))
                for pair in unknown { writablePairs[pair] = accepted.contains(pair) }
            }
            check = task
            try await task.value
        }
        return Set(pairs.filter { writablePairs[$0] == true })
    }

    /// Records tags and groups a save accepted but left in the file, so they show as read-only from then on.
    func reject(_ ids: [FieldID], in url: URL) {
        guard !ids.isEmpty else { return }
        rejected[url.standardizedFileURL.path, default: []].formUnion(ids.map { "\($0.group):\($0.name)" })
    }

    func rejections(for url: URL) -> Set<String> {
        rejected[url.standardizedFileURL.path] ?? []
    }

    func rejections(for urls: [URL]) -> [URL: Set<String>] {
        guard !rejected.isEmpty else { return [:] }
        var map: [URL: Set<String>] = [:]
        for url in urls {
            if let set = rejected[url.standardizedFileURL.path], !set.isEmpty {
                map[url] = set
            }
        }
        return map
    }

    static func arguments(_ changes: Changes) throws -> [String] {
        var args: [String] = []
        for (id, value) in changes.edits.sorted(by: { ($0.key.group, $0.key.name) < ($1.key.group, $1.key.name) }) {
            args.append("-\(id.group):\(id.name)=\(value)")
        }
        for id in changes.deletions.sorted(by: { ($0.group, $0.name) < ($1.group, $1.name) }) {
            args.append("-\(id.group):\(id.name)=")
        }
        let valid = try NSRegularExpression(pattern: "^[A-Za-z0-9_][A-Za-z0-9_-]*(:[A-Za-z0-9_][A-Za-z0-9_-]*)?$")
        for f in changes.additions where !f.name.isEmpty {
            let ns = f.name as NSString
            guard valid.firstMatch(in: f.name, range: NSRange(location: 0, length: ns.length)) != nil else {
                throw MetadataError.invalidTagName(f.name)
            }
            args.append("-\(f.name)=\(f.value)")
        }
        return args
    }

    /// Writes in place; throws on any error or warning so a half-applied edit is never kept.
    func write(_ url: URL, arguments: [String]) async throws {
        // Never stop an in-flight write on receipt of diagnostics.
        let result = try await run(Self.common + ["-overwrite_original", "-sep", ", "] + arguments + [url.path],
                                   outputLimit: nil)
        let out = String(decoding: result.out, as: UTF8.self)
        let problems = Self.problems(result.err)
        let assigns = arguments.contains { !$0.hasSuffix("=") }
        if result.status != 0 || !problems.isEmpty || (assigns && !out.contains("1 image files updated")) {
            let names = arguments.filter { !$0.hasSuffix("=") }.compactMap { $0.split(separator: "=").first?.dropFirst() }
            throw problems.joined(separator: "\n").nonEmpty.map(MetadataError.exiftool) ?? MetadataError.formatCannotStore(fields: names.map(String.init))
        }
    }

    /// Values that tell other software a file was edited: the XMP toolkit string and the IPTC digest.
    struct Fingerprint: Equatable {
        var toolkit: String?
        var digest: String?
        var currentDigest: String?
    }

    func fingerprints(_ urls: [URL]) async throws -> [Fingerprint] {
        let result = try await run(
            Self.common + ["-json", "-G1", "-XMP-x:XMPToolkit", "-Photoshop:IPTCDigest", "-File:CurrentIPTCDigest"] + urls.map(\.path))
        let objects = try OrderedJSON.parseObjects(result.out).map { Dictionary($0, uniquingKeysWith: { a, _ in a }) }
        return urls.map { url in
            let o = objects.first { $0["SourceFile"] == url.path } ?? [:]
            return Fingerprint(toolkit: o["XMP-x:XMPToolkit"], digest: o["Photoshop:IPTCDigest"], currentDigest: o["File:CurrentIPTCDigest"])
        }
    }

    /// The raw XMP packet of a file (empty when it has none).
    func xmp(_ url: URL) async throws -> [UInt8] {
        [UInt8](try await run(Self.common + ["-b", "-XMP", url.path]).out)
    }

    /// Raw binary payload of a single tag (such as an embedded thumbnail or cover art).
    func binary(_ url: URL, tag: String) async -> Data? {
        guard let result = try? await run(Self.common + ["-b", "-\(tag)", url.path], cancellable: true,
                                          outputLimit: MetadataFile.embeddedImageByteLimit),
              result.status == 0, !result.out.isEmpty else { return nil }
        return result.out
    }

    func tagNames() async throws -> Set<String> {
        if let writableNames { return writableNames }
        if let listing { return try await listing.value }
        let task = Task {
            defer { listing = nil }
            let names = Set(try await ask(["-listw"]))
            writableNames = names
            return names
        }
        listing = task
        return try await task.value
    }

    /// The lines the checker answers with.
    private func ask(_ questions: [String]) async throws -> [String] {
        try requireScript()
        let answer = try await checker.run(questions)
        return String(decoding: answer.out, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }

    func sortedTagNames() async throws -> [String] {
        if let sortedWritableNames { return sortedWritableNames }
        let sorted = try await tagNames().sorted()
        sortedWritableNames = sorted
        return sorted
    }

    private static func displayValue(_ s: String) -> String {
        let b = Array(s.utf8)
        func digits(_ r: Range<Int>) -> Bool { b[r].allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
        if b.count >= 10, b[4] == 0x3A, b[7] == 0x3A, digits(0..<4), digits(5..<7), digits(8..<10), b.count == 10 || b[10] == 0x20 {
            return s.prefix(4) + "-" + s.dropFirst(5).prefix(2) + "-" + s.dropFirst(8)
        }
        return s
    }

    private static func problems(_ err: Data) -> [String] {
        String(decoding: err, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.contains("[minor]") }
            .map { $0.replacingOccurrences(of: "Error: ", with: "").replacingOccurrences(of: "Warning: ", with: "") }
    }

    /// Runs an ExifTool command on the first long-lived process that is free.
    private func run(
        _ args: [String], cancellable: Bool = false, outputLimit: Int? = ExifToolProcess.readLimit
    ) async throws -> Output {
        try requireScript()
        if cancellable { try Task.checkCancellation() }
        let process = await claimProcess()
        if cancellable && Task.isCancelled {
            release(process)
            throw CancellationError()
        }
        do {
            let output = try await process.run(args, cancellable: cancellable, outputLimit: outputLimit)
            release(process)
            return output
        } catch {
            discard()
            throw error
        }
    }

    private func requireScript() throws {
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw MetadataError.exiftool("ExifTool script not found at \(script.path).")
        }
    }

    /// An idle process, or else the first one to become free. Others are started while the pool has room, but
    /// the command does not wait for one in particular: starting can take longer than the commands ahead.
    private func claimProcess() async -> ExifToolProcess {
        removeExited()
        if let ready = idle.popLast() { return ready }
        return await withCheckedContinuation {
            waiting.append($0)
            startNeeded()
        }
    }

    /// Processes exit by themselves after a quiet spell.
    private func removeExited() {
        let alive = idle.filter(\.isRunning)
        processCount -= idle.count - alive.count
        idle = alive
    }

    /// Starts processes for the commands that wait. macOS may inspect new processes one after the other, so one
    /// worker and the checker, which bring the first result, go ahead. The rest follow a few at a time.
    private func startNeeded() {
        // The first worker may already be serving commands. Don't start a second one ahead of the checker.
        guard processCount == 0 || !checkerIsStarting else { return }
        let limit = processCount == starting ? 1 : Self.startsAtOnce
        while starting < min(limit, waiting.count), processCount < maxProcesses { startProcess() }
    }

    private func startProcess() {
        if processCount == 0 && !checkerIsStarting { startChecker() }
        processCount += 1
        starting += 1
        let process = ExifToolProcess(arguments: ExifToolProcess.workerArguments(script: script))
        Task {
            // A process that cannot start still answers a waiting command, which then reports why.
            _ = try? await process.run(["-ver"])
            starting -= 1
            release(process)
            startNeeded()
        }
    }

    private func startChecker() {
        checkerIsStarting = true
        Task {
            _ = try? await checker.run([])
            checkerIsStarting = false
            startNeeded()
        }
    }

    /// Hands a free process to the next command. One over the limit ends here, when its last reference goes.
    private func release(_ process: ExifToolProcess) {
        if processCount > maxProcesses {
            processCount -= 1
        } else if waiting.isEmpty {
            idle.append(process)
        } else {
            waiting.removeFirst().resume(returning: process)
        }
    }

    /// A process ended with its command, by failing or by being cancelled.
    private func discard() {
        processCount -= 1
        startNeeded()
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
