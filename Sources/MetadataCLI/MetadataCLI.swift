import Foundation
import MetadataKit

/// Command-line interface for MetadataKit:
///   metadata audit <file> [--json] [--fail-on-findings]
///   metadata clean <file> [--preset social|legal|studio|all] [--output <file-or-dir>] [--cert <report.pdf|report.json>] [--dry-run] [--json]
///   metadata diff <file1> <file2> [--json]
///   metadata timeshift <file> --seconds <signed-seconds> [--dry-run] [--json]
///   metadata --version
@main
struct MetadataCLI {

    struct ParsedArgs {
        let positionals: [String]
        let flags: Set<String>
        let options: [String: String]
    }

    enum CLIError: LocalizedError {
        case usage(String)
        case invalidOption(String)
        case missingValue(String)
        case invalidPreset(String)
        case invalidSeconds(String)
        case invalidOutputPath(String)
        case unusableExifTool(String, String)
        case unsupportedExifTool(String, String)

        var errorDescription: String? {
            switch self {
            case .usage(let msg): msg
            case .invalidOption(let flag): "Unknown option: \(flag)"
            case .missingValue(let flag): "Missing value for option: \(flag)"
            case .invalidPreset(let value): "Unknown preset '\(value)'. Expected one of: social, legal, studio, all."
            case .invalidSeconds(let value): "Invalid --seconds value '\(value)'. Expected a finite signed number (e.g. 3600 or -1800)."
            case .invalidOutputPath(let path): "Invalid output path: \(path)"
            case .unusableExifTool(let path, let reason): "Could not run ExifTool at \(path): \(reason)"
            case .unsupportedExifTool(let path, let version):
                "ExifTool \(version) at \(path) is not supported. Version "
                    + "\(ExifToolDiscovery.minimumVersion.major).\(ExifToolDiscovery.minimumVersion.minor) or later is required."
            }
        }
    }

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            printUsage()
            Foundation.exit(1)
        }
        switch cmd {
        case "-h", "--help", "help":
            printUsage()
            return
        case "-v", "--version", "version":
            print("metadata \(cliVersion())")
            return
        default:
            break
        }

        // Put back any original a crash interrupted mid-save before touching files.
        CommitJournal.recoverInterrupted()
        do {
            let exiftool = try await prepareExifTool()
            let tail = Array(args.dropFirst())
            switch cmd {
            case "audit":
                let exitCode = try await runAudit(tail, exiftool: exiftool)
                if exitCode != 0 { Foundation.exit(exitCode) }
            case "clean":
                try await runClean(tail, exiftool: exiftool)
            case "diff":
                try await runDiff(tail, exiftool: exiftool)
            case "timeshift":
                try await runTimeShift(tail, exiftool: exiftool)
            default:
                fputs("Unknown command: \(cmd)\n\n", stderr)
                printUsage(toStderr: true)
                Foundation.exit(1)
            }
        } catch {
            fputs("error: \(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func cliVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    }

    private static func resolvedExecutableURL() -> URL {
        let raw = CommandLine.arguments.first ?? "metadata"
        let url: URL
        if raw.contains("/") {
            url = URL(fileURLWithPath: raw)
        } else {
            // Resolve through PATH if invoked as bare binary name.
            let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
            let found = pathEnv
                .split(separator: ":")
                .map { URL(fileURLWithPath: String($0)).appendingPathComponent(raw) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
            url = found ?? URL(fileURLWithPath: raw)
        }
        return url.resolvingSymlinksInPath()
    }

    /// The ExifTool to run. The bundled copy is used as is. Any other is announced on standard error with its
    /// path and version, and refused when older than the supported minimum.
    private static func prepareExifTool() async throws -> ExifTool {
        let found = ExifToolDiscovery.choose(
            environment: ProcessInfo.processInfo.environment,
            executable: resolvedExecutableURL()
        ) { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let choice = found else {
            // Commands that read files natively (Office, PDF) still work; ExifTool reports its absence when needed.
            return ExifTool(script: URL(fileURLWithPath: ExifToolDiscovery.homebrewPath))
        }
        let exiftool = ExifTool(script: choice.script)
        guard choice.needsVerification else { return exiftool }

        let version: String
        do {
            version = try await exiftool.version()
        } catch {
            throw CLIError.unusableExifTool(choice.script.path, error.localizedDescription)
        }
        fputs(ExifToolDiscovery.notice(for: choice, version: version) + "\n", stderr)
        guard ExifToolDiscovery.isSupported(version: version) else {
            throw CLIError.unsupportedExifTool(choice.script.path, version)
        }
        return exiftool
    }

    private static func parse(
        _ args: [String],
        booleanFlags: Set<String>,
        valueOptions: Set<String>
    ) throws -> ParsedArgs {
        var positionals: [String] = []
        var flags: Set<String> = []
        var options: [String: String] = [:]
        var i = 0
        var stopParsingFlags = false

        while i < args.count {
            let arg = args[i]
            if stopParsingFlags {
                positionals.append(arg)
                i += 1
                continue
            }
            if arg == "--" {
                stopParsingFlags = true
                i += 1
                continue
            }
            if arg == "-h" || arg == "--help" {
                flags.insert("--help")
                i += 1
                continue
            }
            if arg.hasPrefix("--"), let eqIdx = arg.firstIndex(of: "=") {
                let key = String(arg[..<eqIdx])
                let val = String(arg[arg.index(after: eqIdx)...])
                guard valueOptions.contains(key) else {
                    throw CLIError.invalidOption(key)
                }
                guard options[key] == nil else { throw CLIError.invalidOption(key) }
                try validateOption(key, value: val)
                options[key] = val
                i += 1
                continue
            }
            if booleanFlags.contains(arg) {
                guard flags.insert(arg).inserted else { throw CLIError.invalidOption(arg) }
                i += 1
                continue
            }
            if valueOptions.contains(arg) {
                guard i + 1 < args.count else {
                    throw CLIError.missingValue(arg)
                }
                guard options[arg] == nil else { throw CLIError.invalidOption(arg) }
                try validateOption(arg, value: args[i + 1])
                options[arg] = args[i + 1]
                i += 2
                continue
            }
            if arg.hasPrefix("-") && arg != "-" {
                throw CLIError.invalidOption(arg)
            }
            positionals.append(arg)
            i += 1
        }
        return ParsedArgs(positionals: positionals, flags: flags, options: options)
    }

    private static func validateOption(_ key: String, value: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.hasPrefix("-") || (key == "--seconds" && Double(value) != nil) else {
            throw CLIError.missingValue(key)
        }
    }

    /// Include broken symbolic links. The actual writes also use exclusive creation.
    private static func requireNewFile(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) != 0, errno == ENOENT else { throw CLIError.invalidOutputPath(url.path) }
    }

    private static func resolveOutputURL(raw: String, source: URL) throws -> URL {
        let trimmed = raw
        guard !trimmed.isEmpty else {
            throw CLIError.invalidOutputPath(raw)
        }
        let candidate = URL(fileURLWithPath: trimmed)
        var isDir: ObjCBool = false
        let existsAsDir = FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir) && isDir.boolValue
        let target: URL
        if trimmed.hasSuffix("/") || existsAsDir {
            let baseName = source.lastPathComponent
            guard !baseName.isEmpty, baseName != ".", baseName != ".." else {
                throw CLIError.invalidOutputPath(raw)
            }
            target = candidate.appendingPathComponent(baseName)
        } else {
            target = candidate
        }
        let finalName = target.lastPathComponent
        guard !finalName.isEmpty, finalName != ".", finalName != ".." else {
            throw CLIError.invalidOutputPath(raw)
        }
        return target
    }

    private static func printUsage(toStderr: Bool = false) {
        let text = """
        metadata — local file metadata audit, sanitization, diff & timestamp CLI

        USAGE:
          metadata audit <file> [--json] [--fail-on-findings]
          metadata clean <file> [--preset social|legal|studio|all] [--output <file-or-dir>] [--cert <report.pdf|report.json>] [--dry-run] [--json]
          metadata diff <file1> <file2> [--json]
          metadata timeshift <file> --seconds <signed-seconds> [--dry-run] [--json]
          metadata --version

        OUTPUTS:
          --output and --cert require new files. Omitting --output edits the original.
          A completed preset may intentionally retain information. Check verifiedClean before sharing;
          remaining lists what is still in the file. Hidden sheets, rows, columns, names and slides are
          reported, never removed.

        PRESETS:
          social   Strip GPS, camera/device serials, software, origin, embedded thumbnails & unique IDs
          legal    Strip author/people, software, origin, edit history, unique IDs, PDF/Word revisions,
                   comments, speaker notes & edit records
          studio   Strip GPS, device serials, origin, previews & unique IDs (keep copyright & camera credits)
          all      Strip every writable metadata field, recoverable document revision history,
                   comments, speaker notes & edit records (default)

        EXIT CODES:
          0  Success (clean or completed)
          1  Usage or runtime error
          2  Privacy findings, comments, speaker notes, edit records, hidden content, hidden revisions, or
             fake redactions detected (with `audit --fail-on-findings`)

        ENVIRONMENT:
          METADATA_EXIFTOOL  Optional path to an exiftool executable (auto-detected if omitted)
        """
        if toStderr {
            fputs(text + "\n", stderr)
        } else {
            print(text)
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func runAudit(_ args: [String], exiftool: ExifTool) async throws -> Int32 {
        let parsed = try parse(args, booleanFlags: ["--json", "--fail-on-findings"], valueOptions: [])
        if parsed.flags.contains("--help") {
            print("usage: metadata audit <file> [--json] [--fail-on-findings]")
            return 0
        }
        guard let filePath = parsed.positionals.first, parsed.positionals.count == 1 else {
            throw CLIError.usage("usage: metadata audit <file> [--json] [--fail-on-findings]")
        }
        let asJSON = parsed.flags.contains("--json")
        let failOnFindings = parsed.flags.contains("--fail-on-findings")
        let url = URL(fileURLWithPath: filePath)
        let inspection = try await SanitizationCertificate.Inspection.read(url, exiftool: exiftool)
        let sections = inspection.sections
        let findings = inspection.findings
        let history = inspection.history
        let fakeRedactions = inspection.fakeRedactions
        let previewField = sections.flatMap(\.fields).first {
            $0.kind == .binary && ["ThumbnailImage", "PreviewImage", "Thumbnail", "JpgFromRaw"].contains($0.id.name)
        }
        let previewData: Data? = if let previewField {
            await MetadataFile.embeddedImage(url, field: previewField, exiftool: exiftool)
        } else {
            nil
        }
        let auth = AuthenticityAnalyzer.analyze(
            url: url, sections: sections, history: history,
            embeddedPreview: previewData, fakeRedactions: fakeRedactions
        )
        let revisions = history?.revisions ?? 0
        let hasRisks = inspection.hasRisks

        if asJSON {
            struct AuditFinding: Encodable {
                let category: String
                let count: Int
                let sampleValues: [String]
            }
            struct Payload: Encodable {
                let file: String
                let path: String
                let findings: [AuditFinding]
                let sensitiveDetails: [String: Int]
                let revisions: Int
                let historyChanges: Int
                let changes: [Change]
                let hidden: [HiddenItem]
                let fakeRedactions: [FakeRedactionFinding]
                let authenticity: [AuthenticitySignal]
                let hasC2PA: Bool
                let aiGenerator: String?
                let hasRisks: Bool
                let fullyChecked: Bool
            }
            let payload = Payload(
                file: url.lastPathComponent,
                path: url.path,
                findings: findings.map { AuditFinding(category: $0.kind.rawValue, count: $0.fields.count, sampleValues: $0.values) },
                sensitiveDetails: Dictionary(grouping: inspection.details, by: { $0.kind.rawValue }).mapValues(\.count),
                revisions: revisions,
                historyChanges: history?.recordedChangeCount ?? 0,
                changes: history?.changes ?? [],
                hidden: inspection.hidden,
                fakeRedactions: fakeRedactions,
                authenticity: auth.signals,
                hasC2PA: auth.hasC2PA,
                aiGenerator: auth.aiGenerator,
                hasRisks: hasRisks,
                fullyChecked: inspection.isFullyChecked
            )
            print(try encodeJSON(payload))
        } else {
            print("Audit: \(url.lastPathComponent)")
            print("  Privacy findings: \(findings.count) categories")
            for f in findings {
                print("    - [\(f.kind.rawValue)] \(f.values.prefix(2).joined(separator: ", "))")
            }
            print("  Sensitive values: \(inspection.details.count)")
            if let history, history.earlierVersionsRecoverable || history.otherChangeCount > 0 {
                print("  History: \(history.revisions) revision(s), \(history.otherChangeCount) recorded change(s)")
            }
            if let notes = history?.notes, !notes.isEmpty {
                print("  Comments, notes and edit records: \(notes.count)")
                for note in notes { print("    - \(line(for: note))") }
            }
            if !inspection.hidden.isEmpty {
                print("  Hidden content:")
                for item in inspection.hidden { print("    - \(line(for: item))") }
            }
            if !inspection.isFullyChecked { print("  \(notCheckedMessage)") }
            if !fakeRedactions.isEmpty {
                print("  FAKE REDACTIONS: \(fakeRedactions.count) region(s)")
                for fr in fakeRedactions {
                    print("    - Page \(fr.page): “\(fr.coveredText)”")
                }
            }
            if !auth.signals.isEmpty {
                print("  Authenticity signals:")
                for s in auth.signals {
                    print("    - [\(s.severity.rawValue.uppercased())] \(s.title): \(s.detail)")
                }
            }
        }

        return (failOnFindings && hasRisks) ? 2 : 0
    }

    private static let notCheckedMessage = "Not fully checked: this file can hold comments, notes or hidden content that can't be read."

    private static func line(for note: Change) -> String {
        let text = (note.after ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
        let source = [note.place, note.author ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
        return "[\(note.kind.rawValue)] " + printable([source, text.isEmpty ? "" : "“\(text)”"].filter { !$0.isEmpty }.joined(separator: ": "))
    }

    private static func line(for item: HiddenItem) -> String {
        let place = switch item.kind {
        case .hiddenSheet, .veryHiddenSheet, .hiddenSlide: "\(item.number)"
        case .hiddenRow, .hiddenColumn: "\(item.count) in sheet \(item.number)"
        case .hiddenName: ""
        }
        let name = item.name.isEmpty ? "" : "“\(printable(item.name))”"
        return "[\(item.kind.rawValue)] " + [place, name].filter { !$0.isEmpty }.joined(separator: ": ")
    }

    /// Whoever wrote the file chose this text. Control characters in it could give commands to the terminal.
    private static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .control }))
    }

    private static func runClean(_ args: [String], exiftool: ExifTool) async throws {
        let parsed = try parse(
            args,
            booleanFlags: ["--dry-run", "--json"],
            valueOptions: ["--preset", "--output", "--cert"]
        )
        if parsed.flags.contains("--help") {
            print("usage: metadata clean <file> [--preset social|legal|studio|all] [--output <file-or-dir>] [--cert <report.pdf|report.json>] [--dry-run] [--json]")
            return
        }
        guard let filePath = parsed.positionals.first, parsed.positionals.count == 1 else {
            throw CLIError.usage("usage: metadata clean <file> [--preset social|legal|studio|all] [--output <file-or-dir>] [--cert <report.pdf|report.json>] [--dry-run] [--json]")
        }
        let presetArg = parsed.options["--preset"] ?? "all"
        let preset: SanitizePreset
        switch presetArg.lowercased() {
        case "social", "socialsafe": preset = .socialSafe
        case "legal", "legalclean": preset = .legalClean
        case "studio", "studiodelivery": preset = .studioDelivery
        case "all", "stripall": preset = .stripAll
        default: throw CLIError.invalidPreset(presetArg)
        }

        let dryRun = parsed.flags.contains("--dry-run")
        let asJSON = parsed.flags.contains("--json")
        let source = URL(fileURLWithPath: filePath)
        let destination: URL = if let rawOutput = parsed.options["--output"] {
            try resolveOutputURL(raw: rawOutput, source: source)
        } else {
            source
        }
        let certPath = parsed.options["--cert"]

        let isCopy = parsed.options["--output"] != nil
        if isCopy {
            try requireNewFile(destination)
            guard destination.pathExtension.lowercased() == source.pathExtension.lowercased() else {
                throw CLIError.invalidOutputPath(destination.path)
            }
        }
        let certURL = certPath.map { URL(fileURLWithPath: $0) }
        if let certURL {
            try requireNewFile(certURL)
            let path = certURL.standardizedFileURL.resolvingSymlinksInPath().path
            guard ["pdf", "json"].contains(certURL.pathExtension.lowercased()), !certURL.hasDirectoryPath,
                  path.caseInsensitiveCompare(destination.standardizedFileURL.resolvingSymlinksInPath().path) != .orderedSame else {
                throw CLIError.invalidOutputPath(certURL.path)
            }
        }
        let original = try await SanitizationCertificate.Inspection.read(source, exiftool: exiftool)
        let beforeSections = original.sections
        let beforeHistory = original.history
        let plan = BatchPlanner.planPreset(url: source, sections: beforeSections, hasRemovableHistory: original.hasRemovableHistory, preset: preset)

        if dryRun {
            if asJSON {
                struct DryRunPayload: Encodable {
                    let source: String
                    let destination: String
                    let preset: String
                    let dryRun: Bool
                    let plannedFieldRemovals: Int
                    let plannedHistoryScrub: Bool
                    let fieldsToRemove: [String]
                }
                let fields = plan.changes.deletions.map { "\($0.group):\($0.name)" }.sorted()
                print(try encodeJSON(DryRunPayload(
                    source: source.path,
                    destination: destination.path,
                    preset: preset.rawValue,
                    dryRun: true,
                    plannedFieldRemovals: plan.removalCount,
                    plannedHistoryScrub: plan.removesHistory,
                    fieldsToRemove: fields
                )))
            } else {
                print("Dry run for \(source.lastPathComponent) -> \(destination.path) using preset '\(preset.rawValue)'")
                print("  Would remove \(plan.removalCount) field(s), historyScrub=\(plan.removesHistory)")
                for fieldID in plan.changes.deletions.sorted(by: { "\($0.group):\($0.name)" < "\($1.group):\($1.name)" }) {
                    print("    - \(fieldID.group):\(fieldID.name)")
                }
                if certPath != nil {
                    print("  Note: certificate is not written during --dry-run.")
                }
            }
            return
        }

        let before = try certURL.map { _ in try original.audit(of: source) }
        if let certURL {
            try FileManager.default.createDirectory(at: certURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try requireNewFile(certURL)
        }
        try original.checkUnchanged(source)
        let remainingFields: [FieldID]
        if isCopy {
            remainingFields = try await MetadataFile.exportCleanCopy(from: source, to: destination, changes: plan.changes, exiftool: exiftool) { staged, remaining in
                guard remaining.isEmpty else { throw CLIError.usage("Selected metadata could not be removed.") }
                let inspected = try await SanitizationCertificate.Inspection.read(staged, exiftool: exiftool)
                if plan.removesHistory, inspected.history?.hasRecordedChanges == true {
                    throw CLIError.usage("Document history is still present.")
                }
                try original.checkUnchanged(source)
            }
        } else {
            remainingFields = try await MetadataFile.save(source, plan.changes, exiftool: exiftool)
        }

        let result = try await SanitizationCertificate.Inspection.read(destination, exiftool: exiftool)
        let removed = result.removedFieldCount(since: original)
        let scrubbed = beforeHistory?.hasRecordedChanges == true && result.history?.hasRecordedChanges != true
        let verifiedClean = result.remaining.isEmpty
        guard remainingFields.isEmpty, !plan.removesHistory || result.history?.hasRecordedChanges != true else {
            throw CLIError.usage("Read-back found metadata that could not be removed. Review the file before sharing.")
        }
        if let certURL, let before {
            let cert = SanitizationCertificate(fileName: destination.lastPathComponent,
                                                before: before, after: try result.audit(of: destination))
            let data = try certURL.pathExtension.lowercased() == "pdf" ? cert.renderPDF() : cert.encodeJSON()
            guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
            try result.checkUnchanged(destination)
            try data.write(to: certURL, options: .withoutOverwriting)
        }

        if asJSON {
            struct CleanPayload: Encodable {
                let source: String
                let destination: String
                let preset: String
                let dryRun: Bool
                let removedFieldCount: Int
                let historyScrubbed: Bool
                let remainingReadOnlyFields: [String]
                let remaining: [SanitizationCertificate.FindingSummary]
                let hidden: [HiddenItem]
                let certificatePath: String?
                let verifiedClean: Bool
            }
            print(try encodeJSON(CleanPayload(
                source: source.path,
                destination: destination.path,
                preset: preset.rawValue,
                dryRun: false,
                removedFieldCount: removed,
                historyScrubbed: scrubbed,
                remainingReadOnlyFields: remainingFields.map { "\($0.group):\($0.name)" },
                remaining: result.remaining,
                hidden: result.hidden,
                certificatePath: certURL?.path,
                verifiedClean: verifiedClean
            )))
        } else {
            if let writtenCertPath = certURL?.path {
                print("Certificate written to \(writtenCertPath) (verifiedClean=\(verifiedClean))")
            }
            print("Cleaned \(destination.path) using preset '\(preset.rawValue)' (\(removed) fields, historyScrubbed=\(scrubbed), verifiedClean=\(verifiedClean)).")
            if result.hasRisks {
                print("  Still in the file:")
                let listedBelow = Set(result.hidden.map(\.kind.rawValue)).union([SanitizationCertificate.FindingSummary.notChecked])
                for item in result.remaining where !listedBelow.contains(item.category) {
                    print("    - [\(item.category)] \(item.count)")
                }
                for item in result.hidden { print("    - \(line(for: item))") }
            }
            if !result.isFullyChecked { print("  \(notCheckedMessage)") }
        }
    }

    private static func runDiff(_ args: [String], exiftool: ExifTool) async throws {
        let parsed = try parse(args, booleanFlags: ["--json"], valueOptions: [])
        if parsed.flags.contains("--help") {
            print("usage: metadata diff <file1> <file2> [--json]")
            return
        }
        guard parsed.positionals.count == 2, let first = parsed.positionals.first, let last = parsed.positionals.last else {
            throw CLIError.usage("usage: metadata diff <file1> <file2> [--json]")
        }
        let leftURL = URL(fileURLWithPath: first)
        let rightURL = URL(fileURLWithPath: last)
        let left = try await MetadataFile.load(leftURL, exiftool: exiftool)
        let right = try await MetadataFile.load(rightURL, exiftool: exiftool)
        let summary = MetadataDiff.compare(left: left, right: right)

        if parsed.flags.contains("--json") {
            struct DiffRowPayload: Encodable {
                let kind: String
                let group: String
                let name: String
                let leftValue: String?
                let rightValue: String?
            }
            struct DiffPayload: Encodable {
                let left: String
                let right: String
                let differenceCount: Int
                let changedCount: Int
                let onlyLeftCount: Int
                let onlyRightCount: Int
                let sameCount: Int
                let differences: [DiffRowPayload]
            }
            let diffs = summary.rows.filter { $0.kind != .same }.map {
                DiffRowPayload(kind: $0.kind.rawValue, group: $0.group, name: $0.name, leftValue: $0.leftValue, rightValue: $0.rightValue)
            }
            print(try encodeJSON(DiffPayload(
                left: leftURL.path,
                right: rightURL.path,
                differenceCount: summary.differenceCount,
                changedCount: summary.changedCount,
                onlyLeftCount: summary.onlyLeftCount,
                onlyRightCount: summary.onlyRightCount,
                sameCount: summary.sameCount,
                differences: diffs
            )))
            return
        }

        print("Differences: \(summary.differenceCount) (changed=\(summary.changedCount), onlyLeft=\(summary.onlyLeftCount), onlyRight=\(summary.onlyRightCount), same=\(summary.sameCount))")
        for row in summary.rows where row.kind != .same {
            print("  [\(row.kind.rawValue)] \(row.group):\(row.name)  |  \(row.leftValue ?? "—")  ->  \(row.rightValue ?? "—")")
        }
    }

    private static func runTimeShift(_ args: [String], exiftool: ExifTool) async throws {
        let parsed = try parse(args, booleanFlags: ["--dry-run", "--json"], valueOptions: ["--seconds"])
        if parsed.flags.contains("--help") {
            print("usage: metadata timeshift <file> --seconds <signed-seconds> [--dry-run] [--json]")
            return
        }
        guard let filePath = parsed.positionals.first, parsed.positionals.count == 1,
              let secStr = parsed.options["--seconds"] else {
            throw CLIError.usage("usage: metadata timeshift <file> --seconds <signed-seconds> [--dry-run] [--json]")
        }
        guard let seconds = Double(secStr), seconds.isFinite else {
            throw CLIError.invalidSeconds(secStr)
        }
        let dryRun = parsed.flags.contains("--dry-run")
        let asJSON = parsed.flags.contains("--json")
        let url = URL(fileURLWithPath: filePath)
        let offset = TimeShiftOffset(seconds: seconds)
        guard offset.isValid else { throw CLIError.invalidSeconds(secStr) }
        let sections = try await MetadataFile.load(url, exiftool: exiftool)
        let plan = MetadataTimeShift.plan(url: url, sections: sections, offset: offset)

        if !dryRun && !plan.isEmpty {
            _ = try await MetadataFile.save(url, plan.changes, exiftool: exiftool)
        }

        if asJSON {
            struct TimeShiftPayload: Encodable {
                let file: String
                let offsetSeconds: Double
                let offsetFormatted: String
                let dryRun: Bool
                let shiftedCount: Int
            }
            print(try encodeJSON(TimeShiftPayload(
                file: url.path,
                offsetSeconds: seconds,
                offsetFormatted: offset.formatted,
                dryRun: dryRun,
                shiftedCount: plan.editCount
            )))
            return
        }

        guard !plan.isEmpty else {
            print("No editable timestamps shifted.")
            return
        }
        let verb = dryRun ? "Would shift" : "Shifted"
        print("\(verb) \(plan.editCount) timestamp(s) by \(offset.formatted) in \(url.lastPathComponent).")
    }
}
