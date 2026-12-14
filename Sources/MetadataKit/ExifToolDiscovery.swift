import Foundation

/// Finds the ExifTool the `metadata` command runs.
///
/// The copy bundled with the app (`<Any>.app/Contents/Resources/exiftool/exiftool`, reached from
/// `Contents/Helpers/metadata` or a symlink to it) is the tested, pinned version and is used silently.
/// Anything else (the `METADATA_EXIFTOOL` developer override, a copy beside a standalone binary, or a
/// Homebrew install) is an unknown version: the command announces its path and version and refuses one
/// older than `minimumVersion`.
public enum ExifToolDiscovery {
    public static let overrideVariable = "METADATA_EXIFTOOL"
    public static let minimumVersion = (major: 13, minor: 0)
    /// Where Homebrew installs ExifTool on Apple silicon; also named in the error when none is found.
    public static let homebrewPath = "/opt/homebrew/bin/exiftool"
    public static let homebrewPaths = [homebrewPath, "/usr/local/bin/exiftool"]

    public enum Origin: Equatable {
        /// `METADATA_EXIFTOOL`.
        case environment
        /// Inside the app bundle the binary belongs to.
        case bundled
        /// In an `exiftool` or `Vendor/exiftool` folder beside a standalone binary.
        case adjacent
        /// Installed by Homebrew.
        case homebrew
    }

    public struct Choice: Equatable {
        public let script: URL
        public let origin: Origin

        /// Whether its version is unknown, so it has to be announced and checked before use.
        public var needsVerification: Bool { origin != .bundled }
    }

    /// The ExifTool to run, or `nil` when none can be found.
    /// - Parameters:
    ///   - executable: The `metadata` binary, with symbolic links resolved.
    ///   - isExecutable: Whether a candidate script exists and can be run.
    public static func choose(environment: [String: String], executable: URL, isExecutable: (URL) -> Bool) -> Choice? {
        if let override = environment[overrideVariable], !override.isEmpty {
            return Choice(script: URL(fileURLWithPath: override), origin: .environment)
        }
        let binDir = executable.deletingLastPathComponent()
        let contentsDir = binDir.deletingLastPathComponent()
        // Only a binary inside an app bundle has a pinned copy; elsewhere `../Resources` is just some folder.
        let isInAppBundle = contentsDir.lastPathComponent == "Contents"
            && contentsDir.deletingLastPathComponent().pathExtension == "app"
        let bundled = isInAppBundle
            ? [Choice(script: contentsDir.appendingPathComponent("Resources/exiftool/exiftool"), origin: .bundled)]
            : []
        let candidates: [Choice] = bundled + [
            Choice(script: binDir.appendingPathComponent("exiftool/exiftool"), origin: .adjacent),
            Choice(script: binDir.appendingPathComponent("Vendor/exiftool/exiftool"), origin: .adjacent),
        ] + homebrewPaths.map { Choice(script: URL(fileURLWithPath: $0), origin: .homebrew) }
        return candidates.first { isExecutable($0.script) }
    }

    /// Whether `version` (as printed by `exiftool -ver`, e.g. "13.65") is at least `minimumVersion`.
    public static func isSupported(version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in
            part.allSatisfy { ("0"..."9").contains($0) } ? Int(part) : nil
        }
        guard let major = numbers.first, numbers.count == parts.count else { return false }
        return (major: major, minor: numbers.dropFirst().first ?? 0) >= minimumVersion
    }

    /// The line printed to standard error before a non-bundled ExifTool is used.
    public static func notice(for choice: Choice, version: String) -> String {
        let source = switch choice.origin {
        case .environment: "from \(overrideVariable)"
        case .adjacent: "found beside the metadata binary"
        case .homebrew: "installed by Homebrew"
        case .bundled: "bundled"
        }
        return "metadata: using ExifTool \(version) \(source) at \(choice.script.path) (not the bundled copy)"
    }
}
