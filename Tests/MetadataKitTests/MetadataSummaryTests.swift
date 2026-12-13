import Foundation
import Testing
@testable import MetadataKit

@Suite struct MetadataSummaryTests {
    @Test func deduplicatesBrandInDeviceAndExtractsAllFacets() {
        let sections = [
            FieldSection(title: "EXIF", fields: [
                Field(id: FieldID(group: "EXIF", name: "Make"), value: "NIKON CORPORATION", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "EXIF", name: "Model"), value: "NIKON Z 8", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "EXIF", name: "Software"), value: "Adobe Lightroom Classic 14.0", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "EXIF", name: "DateTimeOriginal"), value: "2026:08:14 10:20:30", isEditable: true, isDeletable: true, kind: .date),
                Field(id: FieldID(group: "EXIF", name: "Artist"), value: "Reid Gao", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "XMP-iptcExt", fields: [
                Field(id: FieldID(group: "XMP-iptcExt", name: "PersonInImage"), value: "Alice, Bob", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "IPTC", fields: [
                Field(id: FieldID(group: "IPTC", name: "City"), value: "Tokyo", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "IPTC", name: "Country-PrimaryLocationName"), value: "Japan", isEditable: true, isDeletable: true),
            ]),
        ]

        let summary = MetadataSummary.extract(from: sections)
        #expect(summary.people == ["Alice", "Bob", "Reid Gao"])
        #expect(summary.device == "NIKON Z 8")
        #expect(summary.software == "Adobe Lightroom Classic 14.0")
        #expect(summary.location == "Tokyo, Japan")
        #expect(summary.captureDate == "2026-08-14")
    }

    @Test func combinesDistinctMakeAndModelAndFormatsGPSFallback() {
        let sections = [
            FieldSection(title: "EXIF", fields: [
                Field(id: FieldID(group: "EXIF", name: "Make"), value: "Apple", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "EXIF", name: "Model"), value: "iPhone 16 Pro", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "GPS", fields: [
                Field(id: FieldID(group: "GPS", name: "GPSPosition"), value: "31 deg 13' 48.00\" N, 121 deg 28' 12.00\" E", isEditable: false, isDeletable: false),
            ]),
        ]

        let summary = MetadataSummary.extract(from: sections)
        #expect(summary.device == "Apple iPhone 16 Pro")
        #expect(summary.location == "31.23°N 121.47°E")
    }

    @Test func treatsPDFCreatorAsSoftwareRatherThanPerson() {
        let sections = [
            FieldSection(title: "PDF", fields: [
                Field(id: FieldID(group: "PDF", name: "Author"), value: "Zhang Wei", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "Creator"), value: "Microsoft Word for Mac", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "CreateDate"), value: "D:20260501120000Z", isEditable: true, isDeletable: true, kind: .date),
            ]),
        ]

        let summary = MetadataSummary.extract(from: sections)
        #expect(summary.people == ["Zhang Wei"])
        #expect(summary.software == "Microsoft Word for Mac")
        #expect(summary.captureDate == "2026-05-01")
    }

    @Test func handlesEmptyAndZeroDateSafely() {
        let sections = [
            FieldSection(title: "EXIF", fields: [
                Field(id: FieldID(group: "EXIF", name: "DateTimeOriginal"), value: "0000:00:00 00:00:00", isEditable: true, isDeletable: true, kind: .date),
            ]),
        ]

        let summary = MetadataSummary.extract(from: sections)
        #expect(summary.isEmpty)
        #expect(summary.captureDate == nil)
    }
}
