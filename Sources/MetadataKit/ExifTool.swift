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
    /// Long-lived ExifTool processes, started on demand, and how many commands each is running.
    private var processes: [ExifToolProcess] = []
    private var commandsInFlight: [ObjectIdentifier: Int] = [:]
    private var writableNames: Set<String>?
    private var sortedWritableNames: [String]?
    /// Whether ExifTool accepts "Group:Tag" (or "Group:all" for removing a group) for writing, by pair.
    private var writablePairs: [String: Bool] = [:]
    /// Pairs a save accepted but left in a particular file, by file path.
    private var rejected: [String: Set<String>] = [:]

    public init(script: URL, maxProcesses: Int = ExifTool.maxParallelWorkers) {
        self.script = script
        self.maxProcesses = max(1, min(64, maxProcesses))
    }

    /// Current runtime maximum number of parallel `-stay_open` ExifTool workers.
    public func currentMaxProcesses() -> Int {
        maxProcesses
    }

    /// Dynamically updates the maximum number of parallel `-stay_open` ExifTool workers at runtime.
    /// Excess idle workers are shut down immediately; busy excess workers exit once their current command finishes.
    public func setMaxProcesses(_ limit: Int) {
        maxProcesses = max(1, min(64, limit))
        trimExcessIdleProcesses()
    }

    /// Spawns and warms up up to `workers` Perl `-stay_open` processes concurrently plus the shared writable tag cache
    /// so large batch scans hit peak throughput immediately instead of staggering Perl startup.
    public func prewarm(workers count: Int? = nil) async {
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        let target = min(max(1, count ?? maxProcesses), maxProcesses)
        while processes.count < target {
            processes.append(ExifToolProcess(script: script))
        }
        let snapshot = Array(processes.prefix(target))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await self.tagNames()
            }
            for proc in snapshot {
                group.addTask {
                    _ = try? await proc.run(["-ver"])
                }
            }
        }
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
    /// Video & media container extensions where `-u` (Unknown) causes ExifTool's `QuickTime.pm` to read
    /// up to 32 MiB of raw `mdat` video payload into RAM per file only to print a non-editable placeholder.
    public static let videoContainerExtensions: Set<String> = [
        "mp4", "mov", "m4v", "m4a", "mkv", "avi", "webm", "3gp", "3g2", "mts", "m2ts", "ts",
    ]

    private static let common = ["-api", "LargeFileSupport=1", "-charset", "filename=UTF8"]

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

    func read(_ url: URL, strict: Bool = false) async throws -> [Field] {
        var args = Self.common + ["-json", "-G1:4", "-a", "-sep", ", "]
        if !Self.videoContainerExtensions.contains(url.pathExtension.lowercased()) {
            args.append("-u")
        }
        args.append(url.path)
        let result = try await run(args, cancellable: true)
        let names = try await tagNames()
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
    func readBatch(_ urls: [URL], fastScan: Bool = false) async -> [URL: Result<[Field], Error>] {
        guard !urls.isEmpty, !Task.isCancelled else { return [:] }
        if urls.count == 1, let only = urls.first {
            do {
                if fastScan || Self.videoContainerExtensions.contains(only.pathExtension.lowercased()) {
                    var args = Self.common + ["-json", "-G1:4", "-a", "-sep", ", "]
                    if fastScan { args.append("-fast") }
                    args.append(only.path)
                    let names = try await tagNames()
                    let output = try await run(args, cancellable: true)
                    guard !output.out.isEmpty else {
                        throw Self.problems(output.err).joined(separator: "\n").nonEmpty.map(MetadataError.exiftool)
                            ?? MetadataError.unreadable(detail: "ExifTool printed nothing")
                    }
                    let parsed = try await Task.detached(priority: .utility) {
                        let first = try Self.checkedObject(output, ext: only.pathExtension.lowercased(), strict: false)
                        return Self.parseObjectEntries(first, writableTagNames: names)
                    }.value
                    let accepted = try await writable(parsed.filter(\.candidate).map { "\($0.id.group):\($0.id.name)" })
                    return [only: .success(Self.buildFields(from: parsed, acceptedPairs: accepted, rejectedPairs: rejections(for: only)))]
                }
                return [only: .success(try await read(only))]
            } catch is CancellationError {
                return [:]
            } catch {
                if Task.isCancelled { return [:] }
                return [only: .failure(error)]
            }
        }

        let containsVideo = urls.contains { Self.videoContainerExtensions.contains($0.pathExtension.lowercased()) }
        let includeUnknown = !fastScan && !containsVideo

        let names: Set<String>
        let output: Output
        do {
            names = try await tagNames()
            if Task.isCancelled { return [:] }
            var args = Self.common + ["-json", "-G1:4", "-a", "-sep", ", "]
            if includeUnknown {
                args.append("-u")
            }
            if fastScan {
                args.append("-fast")
            }
            args.append(contentsOf: urls.map(\.path))
            output = try await run(args, cancellable: true)
        } catch is CancellationError {
            return [:]
        } catch {
            if Task.isCancelled { return [:] }
            var fallback: [URL: Result<[Field], Error>] = [:]
            for url in urls {
                if Task.isCancelled { return [:] }
                do {
                    fallback[url] = .success(try await read(url))
                } catch is CancellationError {
                    return [:]
                } catch {
                    fallback[url] = .failure(error)
                }
            }
            return fallback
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

        // Only retry files missing or errored from the batch response so per-file error diagnostics stay exact.
        for url in parsedBatch.missing {
            if Task.isCancelled { break }
            do {
                results[url] = .success(try await read(url))
            } catch is CancellationError {
                break
            } catch {
                results[url] = .failure(error)
            }
        }
        return results
    }

    /// Reads read-only metadata (such as companion `.xmp` sidecars) in one batch command without writability checks.
    func readReadOnlyBatch(_ urls: [URL]) async -> [URL: [Field]] {
        guard !urls.isEmpty, !Task.isCancelled else { return [:] }
        guard let output = try? await run(Self.common + ["-json", "-G1:4", "-a", "-sep", ", "] + urls.map(\.path), cancellable: true),
              !output.out.isEmpty, !Task.isCancelled else { return [:] }

        return await Task.detached(priority: .utility) {
            var byPath: [String: URL] = [:]
            var byStandardPath: [String: URL] = [:]
            for url in urls {
                byPath[url.path] = url
                byStandardPath[url.standardizedFileURL.path] = url
            }

            let objects = (try? OrderedJSON.parseObjects(output.out)) ?? []
            var results: [URL: [Field]] = [:]
            for obj in objects {
                guard let sourcePath = obj.first(where: { $0.key == "SourceFile" })?.value else { continue }
                let targetURL = byPath[sourcePath] ?? byStandardPath[URL(fileURLWithPath: sourcePath).standardizedFileURL.path]
                guard let targetURL else { continue }
                if obj.contains(where: { $0.key == "ExifTool:Error" }) { continue }
                let entries = Self.parseObjectEntries(obj, writableTagNames: [])
                results[targetURL] = entries.map { e in
                    Field(id: e.id, value: e.value, isEditable: false, isDeletable: false)
                }
            }
            return results
        }.value
    }

    /// The "Group:Tag" pairs ExifTool accepts for writing, checked with its own validation and no file.
    func writable(_ pairs: [String]) async throws -> Set<String> {
        let unknown = Array(Set(pairs.filter { writablePairs[$0] == nil }))
        if !unknown.isEmpty {
            // `configFile = ''` must be set before the module loads, or it reads `.ExifTool_config`.
            let check = "BEGIN { $Image::ExifTool::configFile = '' } use Image::ExifTool; my $et = Image::ExifTool->new; for (@ARGV) { my ($n) = $et->SetNewValue($_); print \"$_\\n\" if $n }"
            let lib = script.deletingLastPathComponent().appendingPathComponent("lib").path
            let result = try await perl(["-I", lib, "-e", check, "--"] + unknown)
            guard result.status == 0 else { throw MetadataError.exiftool(Self.problems(result.err).joined(separator: "\n")) }
            let ok = Set(String(decoding: result.out, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init))
            for pair in unknown { writablePairs[pair] = ok.contains(pair) }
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
        let result = try await run(Self.common + ["-overwrite_original", "-sep", ", "] + arguments + [url.path])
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
        guard let out = (try? await run(Self.common + ["-b", "-\(tag)", url.path]))?.out, !out.isEmpty else { return nil }
        return out
    }

    func tagNames() async throws -> Set<String> {
        if let writableNames { return writableNames }
        let result = try await run(["-listw"])
        let names = Set(
            String(decoding: result.out, as: UTF8.self)
                .split(whereSeparator: \.isNewline).dropFirst()
                .flatMap { $0.split(separator: " ").map(String.init) })
        writableNames = names
        return names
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

    /// Runs an ExifTool command on a long-lived process: an idle one, a new one while fewer than
    /// `maxProcesses` exist, otherwise the one with the shortest queue.
    private func run(_ args: [String], cancellable: Bool = false) async throws -> Output {
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw MetadataError.exiftool("ExifTool script not found at \(script.path).")
        }
        if cancellable && Task.isCancelled {
            throw CancellationError()
        }
        let process = claimProcess()
        let key = ObjectIdentifier(process)
        commandsInFlight[key, default: 0] += 1
        defer {
            commandsInFlight[key, default: 1] -= 1
            if processes.count > maxProcesses {
                trimExcessIdleProcesses()
            }
        }
        return try await process.run(args, cancellable: cancellable)
    }

    private func claimProcess() -> ExifToolProcess {
        func load(_ process: ExifToolProcess) -> Int { commandsInFlight[ObjectIdentifier(process), default: 0] }
        if let idle = processes.first(where: { load($0) == 0 }) { return idle }
        if processes.count >= maxProcesses, let least = processes.min(by: { load($0) < load($1) }) { return least }
        let added = ExifToolProcess(script: script)
        processes.append(added)
        return added
    }

    private func trimExcessIdleProcesses() {
        guard processes.count > maxProcesses else { return }
        var idx = processes.count - 1
        while processes.count > maxProcesses && idx >= 0 {
            let p = processes[idx]
            let key = ObjectIdentifier(p)
            if commandsInFlight[key, default: 0] == 0 {
                processes.remove(at: idx)
                commandsInFlight.removeValue(forKey: key)
            }
            idx -= 1
        }
    }

    /// Runs Perl once, for the checks that use ExifTool's library without its command line.
    private func perl(_ args: [String]) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = ExifToolProcess.perl
                p.arguments = args
                p.environment = ExifToolProcess.environment
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    continuation.resume(throwing: error)
                    return
                }
                nonisolated(unsafe) var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                continuation.resume(returning: Output(out: outData, err: errData, status: p.terminationStatus))
            }
        }
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
