import Foundation
import Testing
@testable import MetadataKit

/// The standalone `metadata` binary must prefer the ExifTool shipped next to it, and must never run another
/// ExifTool silently: an override or a Homebrew copy is announced with its path and version, and versions
/// older than the supported minimum are refused.
@Suite struct ExifToolDiscoveryTests {
    private let app = URL(fileURLWithPath: "/Applications/Some.app/Contents/Helpers/metadata")
    private let bundled = "/Applications/Some.app/Contents/Resources/exiftool/exiftool"
    private let homebrew = "/opt/homebrew/bin/exiftool"
    private let intelHomebrew = "/usr/local/bin/exiftool"

    private func choose(_ environment: [String: String] = [:], executable: URL? = nil, present: Set<String>)
        -> ExifToolDiscovery.Choice?
    {
        ExifToolDiscovery.choose(environment: environment, executable: executable ?? app) { present.contains($0.path) }
    }

    @Test func prefersTheBundledCopyOverHomebrew() throws {
        let choice = try #require(choose(present: [bundled, homebrew, intelHomebrew]))
        #expect(choice.script.path == bundled)
        #expect(choice.origin == .bundled)
        #expect(!choice.needsVerification)
    }

    @Test func fallsBackToHomebrewOnlyWhenNothingIsBundled() throws {
        let standalone = URL(fileURLWithPath: "/Users/me/bin/metadata")
        let choice = try #require(choose(executable: standalone, present: [homebrew, intelHomebrew]))
        #expect(choice.script.path == homebrew)
        #expect(choice.origin == .homebrew)
        #expect(choice.needsVerification)

        let intel = try #require(choose(executable: standalone, present: [intelHomebrew]))
        #expect(intel.script.path == intelHomebrew)
        #expect(intel.origin == .homebrew)
    }

    @Test func environmentOverrideIsHonouredButMustBeVerified() throws {
        let custom = "/Users/me/exiftool-dev/exiftool"
        let choice = try #require(choose(["METADATA_EXIFTOOL": custom], present: [bundled]))
        #expect(choice.script.path == custom)
        #expect(choice.origin == .environment)
        #expect(choice.needsVerification)
    }

    @Test func emptyOverrideIsIgnored() throws {
        let choice = try #require(choose(["METADATA_EXIFTOOL": ""], present: [bundled]))
        #expect(choice.origin == .bundled)
    }

    @Test func copiesBesideTheBinaryAreNotTreatedAsBundled() throws {
        let standalone = URL(fileURLWithPath: "/Users/me/bin/metadata")
        let choice = try #require(choose(executable: standalone, present: ["/Users/me/bin/exiftool/exiftool", homebrew]))
        #expect(choice.script.path == "/Users/me/bin/exiftool/exiftool")
        #expect(choice.origin == .adjacent)
        #expect(choice.needsVerification)
    }

    /// Only `<Any>.app/Contents/Resources` is the pinned copy. A standalone binary in some `bin` folder must not
    /// silently trust whatever sits in a sibling `Resources/exiftool` folder.
    @Test func resourcesFolderOutsideAnAppBundleIsNotTreatedAsBundled() throws {
        let standalone = URL(fileURLWithPath: "/Users/me/tools/bin/metadata")
        let lookalike = "/Users/me/tools/Resources/exiftool/exiftool"
        let choice = try #require(choose(executable: standalone, present: [lookalike, homebrew]))
        #expect(choice.origin != .bundled)
        #expect(choice.needsVerification)

        let notAnApp = URL(fileURLWithPath: "/Users/me/Folder/Contents/Helpers/metadata")
        let inFolder = "/Users/me/Folder/Contents/Resources/exiftool/exiftool"
        #expect(choose(executable: notAnApp, present: [inFolder])?.needsVerification != false)
    }

    @Test func findsNothingWhenNoExifToolExists() {
        #expect(choose(executable: URL(fileURLWithPath: "/Users/me/bin/metadata"), present: []) == nil)
    }

    @Test(arguments: ["13.00", "13.65", "13.9", "14.01", "100.0"])
    func acceptsSupportedVersions(_ version: String) {
        #expect(ExifToolDiscovery.isSupported(version: version))
    }

    @Test(arguments: ["12.99", "12.40", "9.99", "", "abc", "13.x", "-13.0"])
    func refusesOlderOrUnreadableVersions(_ version: String) {
        #expect(!ExifToolDiscovery.isSupported(version: version))
    }

    @Test func notesNameThePathAndVersion() {
        let choice = ExifToolDiscovery.Choice(script: URL(fileURLWithPath: homebrew), origin: .homebrew)
        let note = ExifToolDiscovery.notice(for: choice, version: "13.10")
        #expect(note.contains(homebrew))
        #expect(note.contains("13.10"))
    }
}
