import Foundation
import Testing
@testable import MetadataKit

/// ExifTool runs inside Perl, so whatever the user's environment or home folder sets for Perl or ExifTool
/// would otherwise run inside every worker: `PERL5OPT`/`PERL5LIB` load extra modules, and
/// `~/.ExifTool_config` (or `$EXIFTOOL_HOME/.ExifTool_config`) is arbitrary Perl that can change how tags
/// are read, written and removed. Both Perl processes must ignore all of it.
@Suite(.serialized) struct ExifToolIsolationTests {
    @Test func workersStartWithTheConfigFileDisabledFirst() {
        let script = URL(fileURLWithPath: "/opt/exiftool/exiftool")
        let arguments = ExifToolProcess.workerArguments(script: script)
        // The exiftool script only honours `-config` as its very first argument.
        #expect(arguments == [script.path, "-config", "", "-stay_open", "True", "-@", "-"])
    }

    @Test func perlRunsWithAFixedMinimalEnvironment() {
        let environment = ExifToolProcess.environment
        #expect(environment["PATH"] == "/usr/bin:/bin")
        #expect(environment["HOME"] == "/var/empty")
        #expect(environment["LC_ALL"] == "C.UTF-8")
        let allowed: Set<String> = ["PATH", "HOME", "LANG", "LC_ALL", "TZ"]
        #expect(Set(environment.keys).isSubset(of: allowed))
        #expect(!environment.keys.contains { $0.hasPrefix("PERL") || $0.hasPrefix("EXIFTOOL") || $0.hasPrefix("DYLD") })
    }

    @Test func reportsTheVersionOfTheExifToolItRuns() async throws {
        let version = try await ExifTool(script: Support.exiftoolScript, maxProcesses: 1).version()
        #expect(version == "13.65")
    }

    @Test func hostilePerlEnvironmentAndConfigFileAreIgnored() async throws {
        let fm = FileManager.default
        let trap = fm.temporaryDirectory.appendingPathComponent("ExifToolIsolation-\(UUID().uuidString)")
        let lib = trap.appendingPathComponent("lib")
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: trap) }

        let moduleMarker = trap.appendingPathComponent("perl5opt-loaded")
        let configMarker = trap.appendingPathComponent("config-loaded")
        try Self.touchingPerl(moduleMarker, package: "malicious")
            .write(to: lib.appendingPathComponent("malicious.pm"), atomically: true, encoding: .utf8)
        try Self.touchingPerl(configMarker, package: nil)
            .write(to: trap.appendingPathComponent(".ExifTool_config"), atomically: true, encoding: .utf8)

        let hostile = [
            "PERL5OPT": "-Mmalicious",
            "PERL5LIB": lib.path,
            "PERLLIB": lib.path,
            "EXIFTOOL_HOME": trap.path,
            "HOME": trap.path,
        ]
        try await Self.withEnvironment(hostile) {
            // A fresh instance, so both the `-stay_open` worker and the one-shot writable() check start
            // under the hostile environment.
            let exiftool = ExifTool(script: Support.exiftoolScript, maxProcesses: 1)
            let url = try Support.copy("ExifTool.jpg")
            try await MetadataFile.save(
                url, changes: [FieldID(group: "XMP-dc", name: "Title"): "isolated"], exiftool: exiftool)
            let sections = try await MetadataFile.load(url, exiftool: exiftool)
            #expect(Support.value(sections, "Title", group: "XMP-dc") == "isolated")
        }

        #expect(!fm.fileExists(atPath: moduleMarker.path), "PERL5OPT/PERL5LIB module ran inside ExifTool's Perl")
        #expect(!fm.fileExists(atPath: configMarker.path), "~/.ExifTool_config ran inside ExifTool's Perl")
    }

    /// With `HOME` fixed, ExifTool still falls back to a `.ExifTool_config` next to the exiftool script.
    /// Only `-config ""` stops that, so a copy of ExifTool with a config file beside it must not load it.
    @Test func configFileBesideTheScriptIsIgnored() async throws {
        let fm = FileManager.default
        let trap = fm.temporaryDirectory.appendingPathComponent("ExifToolIsolation-\(UUID().uuidString)")
        let copy = trap.appendingPathComponent("exiftool")
        try fm.createDirectory(at: trap, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: trap) }
        try fm.copyItem(at: Support.exiftoolScript.deletingLastPathComponent(), to: copy)

        let marker = trap.appendingPathComponent("config-loaded")
        try Self.touchingPerl(marker, package: nil)
            .write(to: copy.appendingPathComponent(".ExifTool_config"), atomically: true, encoding: .utf8)

        let exiftool = ExifTool(script: copy.appendingPathComponent("exiftool"), maxProcesses: 1)
        let sections = try await MetadataFile.load(Support.copy("ExifTool.jpg"), exiftool: exiftool)
        #expect(!sections.isEmpty)
        #expect(!fm.fileExists(atPath: marker.path), ".ExifTool_config beside the script ran inside ExifTool's Perl")
    }

    /// The one-shot writable() check runs `perl -e`, for which ExifTool looks for `.ExifTool_config` in the
    /// current directory, the folder the `metadata` command was started in. That folder can hold untrusted files.
    @Test func configFileInTheWorkingDirectoryIsIgnoredByTheWritableCheck() async throws {
        let fm = FileManager.default
        let trap = fm.temporaryDirectory.appendingPathComponent("ExifToolIsolation-\(UUID().uuidString)")
        try fm.createDirectory(at: trap, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: trap) }
        let marker = trap.appendingPathComponent("config-loaded")
        try Self.touchingPerl(marker, package: nil)
            .write(to: trap.appendingPathComponent(".ExifTool_config"), atomically: true, encoding: .utf8)

        let previous = fm.currentDirectoryPath
        #expect(fm.changeCurrentDirectoryPath(trap.path))
        defer { fm.changeCurrentDirectoryPath(previous) }
        // A fresh instance has no cached answers, so this runs Perl.
        let exiftool = ExifTool(script: Support.exiftoolScript, maxProcesses: 1)
        let accepted = try await exiftool.writable(["XMP-dc:Title"])
        #expect(accepted == ["XMP-dc:Title"])
        #expect(!fm.fileExists(atPath: marker.path), "./.ExifTool_config ran inside the writable() check")
    }

    /// Perl source that creates `marker` when it is loaded.
    private static func touchingPerl(_ marker: URL, package: String?) -> String {
        let header = package.map { "package \($0);\n" } ?? ""
        return header + "open(my $fh, '>', q{\(marker.path)}) and close($fh);\n1;\n"
    }

    /// Sets environment variables of this test process for the duration of `body`, then restores them.
    private static func withEnvironment(_ values: [String: String], _ body: () async throws -> Void) async throws {
        let previous = values.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for (key, value) in values { setenv(key, value, 1) }
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        try await body()
    }
}
