import Foundation
import Testing
@testable import MetadataKit

@Suite struct InsightsTests {
    @Test(arguments: ["RelativeAltitude", "GimbalPitchDegree"])
    func aerialCaptureFields(name: String) {
        func field(_ group: String) -> Field {
            Field(id: FieldID(group: group, name: name), value: "12.0", isEditable: false, isDeletable: false)
        }
        #expect(FieldCatalog.isCommon(field("XMP-drone-dji")))
        #expect(!FieldCatalog.isCommon(field("DJI")))
    }

    @Test func photoFindings() async throws {
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        let findings = Findings.analyze(s)
        let kinds = Set(findings.map(\.kind))
        #expect(kinds.isSuperset(of: [.people, .device, .software, .preview]))
        let people = try #require(findings.first { $0.kind == .people })
        #expect(people.values.contains("Phil Harvey"))
        #expect(people.removable.allSatisfy { id in s.flatMap(\.fields).first { $0.id == id }?.isDeletable == true })
        let device = try #require(findings.first { $0.kind == .device })
        #expect(device.values.contains("FUJIFILM"))
        #expect(!device.fields.contains { $0.group.hasPrefix("ICC") }, "a colour profile's maker is not a capture device")
    }

    @Test func documentFindings() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        let findings = Findings.analyze(s)
        #expect(findings.first { $0.kind == .people }?.values.contains("Author: Jeff") == true)
        #expect(findings.first { $0.kind == .software }?.values.contains("Microsoft Macintosh Word") == true)
        #expect(findings.first { $0.kind == .history }?.fields.contains { $0.name == "TotalEditTime" } == true)
        #expect(findings.first { $0.kind == .origin }?.values.contains("the hyperlink base goes here!") == true)
    }

    @Test func pdfCreatorIsSoftware() async throws {
        let s = try await MetadataFile.load(Support.fixture("PDF.pdf"), exiftool: Support.exiftool)
        let findings = Findings.analyze(s)
        #expect(findings.first { $0.kind == .software }?.values.contains("Adobe Photoshop 7.0") == true)
        #expect(findings.first { $0.kind == .people }?.fields.contains(FieldID(group: "PDF", name: "Creator")) != true)
    }

    @Test func commonFieldsAreSorted() async throws {
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        let fields = s.flatMap(\.fields)
        #expect(fields.first { $0.id == FieldID(group: "IFD0", name: "Make") }.map(FieldCatalog.isCommon) == true)
        #expect(fields.first { $0.id == FieldID(group: "IFD0", name: "YCbCrPositioning") }.map(FieldCatalog.isCommon) == false)
        #expect(fields.filter { $0.id.group.hasPrefix("FujiFilm") }.allSatisfy { !FieldCatalog.isCommon($0) })
        #expect(fields.filter { $0.id.copy > 0 }.allSatisfy { !FieldCatalog.isCommon($0) })
        let common = fields.filter(FieldCatalog.isCommon).count
        #expect(common > 10 && common < fields.count / 3)
    }

    @Test func factSheetStaysWithinBudgetAndLeadsWithFindings() async throws {
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        let sheet = FactSheet.make(fileName: "ExifTool.jpg", fields: FactSheet.prioritized(s), namer: \.label, budget: 1500)
        #expect(sheet.text.count <= 1500 + 40)
        #expect(sheet.facts.prefix(12).contains { $0.value == "Phil Harvey" })
        #expect(sheet.text.contains("more fields left out"))
        #expect(!sheet.text.contains("Binary data"))
    }

    @Test func locationLeadsWithPosition() {
        func field(_ group: String, _ name: String, _ value: String) -> Field {
            Field(id: FieldID(group: group, name: name), value: value, isEditable: group != "Composite", isDeletable: group != "Composite")
        }
        let sections = [
            FieldSection(title: "GPS", fields: [
                field("GPS", "GPSVersionID", "2.3.0.0"),
                field("GPS", "GPSLatitudeRef", "North"),
                field("GPS", "GPSLatitude", #"31 deg 13' 49.44""#),
                field("GPS", "GPSLongitudeRef", "East"),
                field("GPS", "GPSLongitude", #"121 deg 28' 25.32""#),
                Field(id: FieldID(group: "GPS", name: "GPSLongitude", copy: 1), value: "121.47", isEditable: false, isDeletable: false),
                Field(id: FieldID(group: "MakerNotes", name: "GPSLatitude"), value: "31.23", isEditable: false, isDeletable: false),
            ]),
            FieldSection(title: "Composite", fields: [field("Composite", "GPSPosition", #"31 deg 13' 49.44" N, 121 deg 28' 25.32" E"#)]),
        ]
        let location = Findings.analyze(sections).first { $0.kind == .location }
        #expect(location?.items.first?.field.id.name == "GPSPosition")
        #expect(location?.items.dropFirst().first?.field.id.name == "GPSLatitude")
        #expect(location?.fields.count == 7)
        #expect(location?.permanent == [FieldID(group: "MakerNotes", name: "GPSLatitude")], "a later copy goes with the first")
        #expect(location?.removable.contains { $0.group == "Composite" } == false)
        #expect(abs((location?.coordinate?.longitude ?? 0) - 121.4737) < 0.0001)
    }

    /// What the Insights panel removes is really gone after saving, including later copies of a tag,
    /// and anything a writer accepts but leaves in place is reported and becomes read-only.
    @Test func removingFindingsClearsThem() async throws {
        let url = try Support.copy("ExifTool.jpg")
        // This fixture carries a second EXIF block and a MIE trailer, so ExifTool writes the position three times.
        try await Support.exiftool.write(url, arguments: ["-GPSLatitude=31.2304", "-GPSLatitudeRef=N", "-GPSLongitude=121.4737", "-GPSLongitudeRef=E"])
        let before = try await MetadataFile.load(url, exiftool: Support.exiftool)
        let findings = Findings.analyze(before).filter { [.location, .device].contains($0.kind) }
        #expect(findings.count == 2)
        #expect(before.flatMap(\.fields).contains { $0.id.name == "GPSLatitude" && $0.id.copy == 1 })
        let permanent = Set(findings.flatMap(\.permanent))
        // Location and camera tags in blocks ExifTool cannot write: a third IPTC record and vendor trailers.
        #expect(!permanent.contains { $0.group == "GPS" })
        #expect(permanent.contains(FieldID(group: "IPTC3", name: "City")))

        let unremoved = try await MetadataFile.save(url, Changes(deletions: Set(findings.flatMap(\.removable))), exiftool: Support.exiftool)
        // ExifTool accepts these MIE trailer tags for writing but leaves them in place.
        #expect(unremoved == [FieldID(group: "MIE-GPS", name: "GPSLatitude"), FieldID(group: "MIE-GPS", name: "GPSLongitude")])
        let after = try await MetadataFile.load(url, exiftool: Support.exiftool)
        #expect(after.flatMap(\.fields).filter { $0.id.group == "MIE-GPS" }.allSatisfy { !$0.isDeletable })
        let remaining = Set(Findings.analyze(after).filter { [.location, .device].contains($0.kind) }.flatMap(\.fields))
        // Nothing stays that was not reported; ExifTool may remove more (the third IPTC record went with the first).
        #expect(remaining.isSubset(of: permanent.union(unremoved)))
        #expect(Set(unremoved).isSubset(of: remaining))
    }

    /// A tag left in one file stays removable in others.
    @Test func leftoversAreRememberedPerFile() async throws {
        let comment = FieldID(group: "File", name: "Comment")
        let odd = try Support.copy("ExifTool.jpg")
        // Removing the COM comment brings up a second one ExifTool reads from an APP10 segment but cannot remove.
        #expect(try await MetadataFile.save(odd, Changes(deletions: [comment]), exiftool: Support.exiftool) == [comment])
        let left = try await MetadataFile.load(odd, exiftool: Support.exiftool).flatMap(\.fields).first { $0.id == comment }
        #expect(left?.value.contains("PhotoStudio") == true)
        #expect(left?.isDeletable == false)
        let other = try await MetadataFile.load(try Support.copy("ExifTool.jpg", as: "Other.jpg"), exiftool: Support.exiftool)
        #expect(other.flatMap(\.fields).first { $0.id == comment }?.isDeletable == true)
    }

    /// Whole-group removal is offered only where ExifTool can remove the group.
    @Test func groupRemovalFollowsExifTool() async throws {
        let sections = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        let deletable = Dictionary(sections.map { ($0.title, $0.isGroupDeletable) }, uniquingKeysWith: { a, _ in a })
        #expect(deletable["IFD0"] == true)
        #expect(deletable["IPTC"] == true)
        #expect(deletable["XMP-dc"] == true)
        #expect(deletable["IPTC3"] == false)
        #expect(deletable["PictureInfo"] == false)
        #expect(deletable["JSON"] == false)
    }

    @Test func coordinates() {
        let c = GeoCoordinate.parse(#"31 deg 13' 48.00" N, 121 deg 28' 12.00" W"#)
        #expect(abs(c!.latitude - 31.23) < 0.0001)
        #expect(abs(c!.longitude + 121.47) < 0.0001)
        #expect(GeoCoordinate.parse("51.5, -0.12")?.longitude == -0.12)
        #expect(GeoCoordinate.parse("hello") == nil)
        #expect(GeoCoordinate.component(#"45 deg 30' 0.00" S"#) == -45.5)
    }
}
