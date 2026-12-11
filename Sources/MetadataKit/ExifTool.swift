import Foundation

/// Runs the bundled ExifTool (a Perl script) for every format it can read and write.
public actor ExifTool {
    private typealias Output = ExifToolProcess.Output

    /// Enough to keep a batch moving without holding many idle Perl interpreters.
    private static let maxProcesses = 4

    private let script: URL
    /// Long-lived ExifTool processes, started on demand, and how many commands each is running.
    private var processes: [ExifToolProcess] = []
    private var commandsInFlight: [ObjectIdentifier: Int] = [:]
    private var writableNames: Set<String>?
    /// Whether ExifTool accepts "Group:Tag" (or "Group:all" for removing a group) for writing, by pair.
    private var writablePairs: [String: Bool] = [:]
    /// Pairs a save accepted but left in a particular file, by file path.
    private var rejected: [String: Set<String>] = [:]

    public init(script: URL) {
        self.script = script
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
    private static let common = ["-api", "LargeFileSupport=1", "-charset", "filename=UTF8"]

    func read(_ url: URL) async throws -> [Field] {
        let result = try await run(Self.common + ["-json", "-G1:4", "-a", "-u", "-sep", ", ", url.path])
        guard !result.out.isEmpty else {
            throw Self.problems(result.err).joined(separator: "\n").nonEmpty.map(MetadataError.exiftool) ?? MetadataError.unreadable(detail: "ExifTool printed nothing")
        }
        let names = try await tagNames()
        var entries: [(id: FieldID, value: String, candidate: Bool)] = []
        // ExifTool numbers copies per tag name across all groups; count them per group instead.
        var seen: [String: Int] = [:]
        for (key, value) in try OrderedJSON.parseObjects(result.out).first ?? [] {
            let parts = key.split(separator: ":").map(String.init)
            guard parts.count >= 2 else { continue }
            let group = parts[0], name = parts[parts.count - 1]
            if Self.hiddenGroups.contains(group) { continue }
            let copy = seen["\(group):\(name)", default: 0]
            seen["\(group):\(name)"] = copy + 1
            let candidate = copy == 0 && names.contains(name) && !Self.lockedGroups.contains(group) && !Self.isStructural(group)
                && (group != "File" || name == "Comment")
            entries.append((FieldID(group: group, name: name, copy: copy), Self.displayValue(value), candidate))
        }
        // A writable tag name is not writable in every group (a second IPTC block, a vendor trailer…).
        let accepted = try await writable(entries.filter(\.candidate).map { "\($0.id.group):\($0.id.name)" })
            .subtracting(rejections(for: url))
        return entries.map { e in
            let canWrite = e.candidate && accepted.contains("\(e.id.group):\(e.id.name)")
            var field = Field(id: e.id, value: e.value, isEditable: canWrite, isDeletable: canWrite)
            if field.kind == .binary { field.isEditable = false }
            return field
        }
    }

    /// The "Group:Tag" pairs ExifTool accepts for writing, checked with its own validation and no file.
    func writable(_ pairs: [String]) async throws -> Set<String> {
        let unknown = Array(Set(pairs.filter { writablePairs[$0] == nil }))
        if !unknown.isEmpty {
            let check = "use Image::ExifTool; my $et = Image::ExifTool->new; for (@ARGV) { my ($n) = $et->SetNewValue($_); print \"$_\\n\" if $n }"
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
        rejected[url.standardizedFileURL.path, default: []].formUnion(ids.map { "\($0.group):\($0.name)" })
    }

    func rejections(for url: URL) -> Set<String> {
        rejected[url.standardizedFileURL.path] ?? []
    }

    static func arguments(_ changes: Changes) throws -> [String] {
        var args: [String] = []
        for (id, value) in changes.edits.sorted(by: { ($0.key.group, $0.key.name) < ($1.key.group, $1.key.name) }) {
            args.append("-\(id.group):\(id.name)=\(value)")
        }
        for id in changes.deletions.sorted(by: { ($0.group, $0.name) < ($1.group, $1.name) }) {
            args.append("-\(id.group):\(id.name)=")
        }
        let valid = try! NSRegularExpression(pattern: "^[A-Za-z0-9_][A-Za-z0-9_-]*(:[A-Za-z0-9_][A-Za-z0-9_-]*)?$")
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
    private func run(_ args: [String]) async throws -> Output {
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw MetadataError.exiftool("ExifTool script not found at \(script.path).")
        }
        let process = claimProcess()
        let key = ObjectIdentifier(process)
        commandsInFlight[key, default: 0] += 1
        defer { commandsInFlight[key, default: 1] -= 1 }
        return try await process.run(args)
    }

    private func claimProcess() -> ExifToolProcess {
        func load(_ process: ExifToolProcess) -> Int { commandsInFlight[ObjectIdentifier(process), default: 0] }
        if let idle = processes.first(where: { load($0) == 0 }) { return idle }
        if processes.count >= Self.maxProcesses, let least = processes.min(by: { load($0) < load($1) }) { return least }
        let added = ExifToolProcess(script: script)
        processes.append(added)
        return added
    }

    /// Runs Perl once, for the checks that use ExifTool's library without its command line.
    private func perl(_ args: [String]) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
                p.arguments = args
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
