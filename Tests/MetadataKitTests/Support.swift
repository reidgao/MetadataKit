import Foundation
@testable import MetadataKit

enum Support {
    /// The package's own copy of ExifTool, in Vendor/exiftool at the package root.
    static let exiftoolScript = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Vendor/exiftool/exiftool")

    static let exiftool = ExifTool(script: exiftoolScript)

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
}
