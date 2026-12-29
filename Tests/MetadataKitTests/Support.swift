import Foundation
@testable import MetadataKit

enum Support {
    /// The package's own copy of ExifTool, in Vendor/exiftool at the package root.
    static let exiftoolScript = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Vendor/exiftool/exiftool")

    static let exiftool = ExifTool(script: exiftoolScript)

    /// A one-off run of the package's ExifTool command line, isolated the same way as the library's own workers,
    /// so neither the developer's `~/.ExifTool_config` nor a test that changes the environment affects it.
    static func exiftoolCommand(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = ExifToolProcess.perl
        process.arguments = [exiftoolScript.path, "-config", ""] + arguments
        process.environment = ExifToolProcess.environment
        return process
    }

    static func fixture(_ name: String) -> URL {
        Bundle.module.resourceURL!.appendingPathComponent("Fixtures/\(name)")
    }

    /// A scratch copy of a fixture, so tests can modify it freely.
    static func copy(_ name: String, as newName: String? = nil) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(newName ?? name)
        try FileManager.default.copyItem(at: fixture(name), to: dest)
        return dest
    }

    static func value(_ sections: [FieldSection], _ name: String, group: String? = nil) -> String? {
        sections.flatMap(\.fields).first { $0.id.name == name && (group == nil || $0.id.group == group) }?.value
    }

    static func change(_ name: String, _ value: String, group: String = "Document") -> [FieldID: String] {
        [FieldID(group: group, name: name): value]
    }

    /// A ZIP entry as stored: its header, name and compressed data.
    static func rawRegion(_ bytes: [UInt8], _ e: ZipArchive.Entry) -> [UInt8] {
        let n = bytes.u16(e.localOffset + 26), m = bytes.u16(e.localOffset + 28)
        return bytes.slice(e.localOffset, 30 + n + m + e.compressedSize)
    }
}
