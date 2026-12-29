import Foundation
import Testing
@testable import MetadataKit

/// Starting Perl with ExifTool takes from tens of milliseconds to most of a second, and launches made at
/// the same time can hold each other up. A folder scan must therefore start few processes, and a command
/// must never wait for a particular one while another is free.
@Suite(.serialized) struct ExifToolPoolTests {
    private static let formats = ["ExifTool.jpg", "PDF.pdf", "XRefStream.pdf", "Edited.pdf"]

    @Test func aScanStartsOneProcessPerWorkerPlusOneForTheWritableChecks() async throws {
        let copy = try InstrumentedExifTool()
        defer { copy.remove() }
        let exiftool = ExifTool(script: copy.script, maxProcesses: 2)
        // Different formats, so the chunks bring tags no earlier chunk has asked about.
        let chunks = try Self.formats.map { name in try (0..<2).map { _ in try Support.copy(name) } }

        let loaded = await withTaskGroup(of: Int.self) { group in
            for chunk in chunks {
                group.addTask { await MetadataFile.loadBatch(chunk, exiftool: exiftool).values.count { (try? $0.get()) != nil } }
            }
            return await group.reduce(0, +)
        }

        #expect(loaded == chunks.count * 2)
        #expect(copy.launches.count <= 3, "started Perl \(copy.launches.count) times")
    }

    /// Launches queue up behind each other on some Macs. What the first rows need must be at the front.
    @Test func theFirstResultDoesNotWaitForProcessesThatServeLaterOnes() async throws {
        // Let the first worker finish its warm-up while the checker is still starting.
        let copy = try InstrumentedExifTool(slowChecker: 1)
        defer { copy.remove() }
        let exiftool = ExifTool(script: copy.script, maxProcesses: 6)
        let files = try (0..<12).map { _ in try Support.copy("ExifTool.jpg") }

        await withTaskGroup(of: Void.self) { group in
            for file in files { group.addTask { _ = try? await MetadataFile.load(file, exiftool: exiftool) } }
        }

        #expect(Set(copy.launches.prefix(2)) == ["checker", "worker"], "started \(copy.launches)")
        #expect(copy.launches.count { $0 == "checker" } == 1 && copy.launches.count <= 7)
    }

    @Test func aPreparedToolReadsWithoutStartingAnything() async throws {
        let copy = try InstrumentedExifTool()
        defer { copy.remove() }
        let exiftool = ExifTool(script: copy.script, maxProcesses: 4)

        await exiftool.prepare()
        await exiftool.prepare()
        for _ in 0..<200 where copy.launches.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(copy.launches.sorted() == ["checker", "worker"])

        _ = try await MetadataFile.load(Support.copy("ExifTool.jpg"), exiftool: exiftool)
        #expect(copy.launches.count == 2)
    }

    @Test func commandsUseAReadyWorkerWhileOthersAreStillStarting() async throws {
        let delay = 8
        let copy = try InstrumentedExifTool(slowWorkersAfterFirst: delay)
        defer { copy.remove() }
        let exiftool = ExifTool(script: copy.script, maxProcesses: 4)
        _ = try await MetadataFile.load(Support.copy("ExifTool.jpg"), exiftool: exiftool)

        let files = try (0..<6).map { _ in try Support.copy("ExifTool.jpg") }
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await withTaskGroup(of: Bool.self) { group in
                for file in files {
                    group.addTask { (try? await MetadataFile.load(file, exiftool: exiftool)) != nil }
                }
                for await loaded in group { #expect(loaded) }
            }
        }
        #expect(elapsed < .seconds(delay / 2), "waited for a worker that was still starting: \(elapsed)")
    }

    @Test func aCancelledCommandDoesNotHoldUpTheNextOne() async throws {
        let exiftool = ExifTool(script: Support.exiftoolScript, maxProcesses: 1)
        let files = try (0..<40).map { _ in try Support.copy("ExifTool.jpg") }
        let scans = (0..<4).map { _ in Task { await exiftool.readBatch(files) } }
        try await Task.sleep(for: .milliseconds(300))
        for scan in scans { scan.cancel() }
        for scan in scans { _ = await scan.value }

        let sections = try await MetadataFile.load(files[0], exiftool: exiftool)
        #expect(!sections.isEmpty)
    }

    /// The long-lived checker replaced a fresh `perl -e` per question. Its answers must be the same ones.
    @Test func theCheckerAnswersLikeAFreshPerlProcess() async throws {
        let exiftool = ExifTool(script: Support.exiftoolScript, maxProcesses: 1)
        let names = try await exiftool.tagNames()
        #expect(names == Set(try Self.output(of: Support.exiftoolCommand(["-listw"]))
            .split(whereSeparator: \.isNewline).dropFirst().flatMap { $0.split(separator: " ").map(String.init) }))

        var pairs: Set<String> = ["EXIF:all", "ICC_Profile:all", "NoSuchGroup:all", "XMP-dc:NoSuchTag"]
        for name in Self.formats {
            let listing = try Self.output(of: Support.exiftoolCommand(["-G1", "-a", "-u", "-s", Support.fixture(name).path]))
            for line in listing.split(whereSeparator: \.isNewline) {
                guard let end = line.firstIndex(of: "]"), let colon = line.firstIndex(of: ":") else { continue }
                let group = line.dropFirst().prefix(upTo: end).trimmingCharacters(in: .whitespaces)
                let tag = line[line.index(after: end)..<colon].trimmingCharacters(in: .whitespaces)
                pairs.formUnion(["\(group):\(tag)", "\(group):all"])
            }
        }
        let check = "BEGIN { $Image::ExifTool::configFile = '' } use Image::ExifTool; my $et = Image::ExifTool->new; "
            + "for (@ARGV) { my ($n) = $et->SetNewValue($_); print \"$_\\n\" if $n }"
        let fresh = Process()
        fresh.executableURL = ExifToolProcess.perl
        fresh.environment = ExifToolProcess.environment
        fresh.arguments = ["-I", Support.exiftoolScript.deletingLastPathComponent().appendingPathComponent("lib").path, "-e", check, "--"]
            + pairs.sorted()
        let expected = Set(try Self.output(of: fresh).split(whereSeparator: \.isNewline).map(String.init))

        #expect(pairs.count > 100 && !expected.isEmpty && expected.count < pairs.count)
        #expect(try await exiftool.writable(Array(pairs)) == expected)
    }

    private static func output(of process: Process) throws -> String {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// A copy of the package's ExifTool that records every process that loads it. Optionally each command-line
/// worker after the first takes some seconds to start, as on a busy Mac.
private struct InstrumentedExifTool {
    let folder: URL
    var script: URL { folder.appendingPathComponent("exiftool/exiftool") }
    private var log: URL { folder.appendingPathComponent("launches") }
    /// "worker" or "checker" for every process so far, in the order they came up.
    var launches: [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: " ").map(String.init) }

    init(slowWorkersAfterFirst seconds: Int = 0, slowChecker: Int = 0) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ExifToolPool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Support.exiftoolScript.deletingLastPathComponent(), to: folder.appendingPathComponent("exiftool"))
        let module = folder.appendingPathComponent("exiftool/lib/Image/ExifTool.pm")
        let hook = """
            BEGIN {
                sleep \(slowChecker) if $0 eq '-e';
                my $first = $0 ne '-e' && mkdir q{\(folder.path)/first-worker};
                if (open(my $log, '>>', q{\(log.path)})) { syswrite($log, $0 eq '-e' ? 'checker ' : 'worker ') }
                sleep \(seconds) if $0 ne '-e' && !$first;
            }

            """
        try (Data(hook.utf8) + Data(contentsOf: module)).write(to: module)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}
