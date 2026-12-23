import Foundation
import Testing
@testable import MetadataKit

@Suite struct PhotoPeopleTests {
    @Test func extractsPeopleAcrossSchemasAndDeduplicates() {
        let sections = [
            FieldSection(title: "XMP-iptcExt", fields: [
                Field(id: FieldID(group: "XMP-iptcExt", name: "PersonInImage"), value: "张三, Alice Smith", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "XMP-mwg-rs", fields: [
                Field(id: FieldID(group: "XMP-mwg-rs", name: "RegionType"), value: "Focus, Face, Face", isEditable: false, isDeletable: false),
                Field(id: FieldID(group: "XMP-mwg-rs", name: "RegionName"), value: "alice smith, 李四", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "XMP-MP", fields: [
                Field(id: FieldID(group: "XMP-MP", name: "RegionPersonDisplayName"), value: "Bob Chen", isEditable: true, isDeletable: true),
            ]),
            FieldSection(title: "XMP-lr", fields: [
                Field(id: FieldID(group: "XMP-lr", name: "HierarchicalSubject"), value: "Travel|Tokyo, People|王五, 人物/赵六", isEditable: true, isDeletable: true),
            ]),
        ]

        let names = PhotoPeople.extract(from: sections)
        #expect(names == ["张三", "Alice Smith", "李四", "Bob Chen", "王五", "赵六"])
    }

    @Test func skipsNonPersonRegionTypes() {
        let barcodeOnly = [
            FieldSection(title: "XMP-mwg-rs", fields: [
                Field(id: FieldID(group: "XMP-mwg-rs", name: "RegionType"), value: "BarCode, Focus", isEditable: false, isDeletable: false),
                Field(id: FieldID(group: "XMP-mwg-rs", name: "RegionName"), value: "SKU-12345, Center", isEditable: false, isDeletable: false),
            ]),
        ]
        #expect(PhotoPeople.extract(from: barcodeOnly).isEmpty)

        let mixedOneToOne = [
            FieldSection(title: "XMP-mwg-rs", fields: [
                Field(id: FieldID(group: "XMP-mwg-rs", name: "RegionType"), value: "BarCode, Face, Pet", isEditable: false, isDeletable: false),
                Field(id: FieldID(group: "XMP-mwg-rs", name: "RegionName"), value: "SKU-999, Claire, Mochi", isEditable: false, isDeletable: false),
            ]),
        ]
        #expect(PhotoPeople.extract(from: mixedOneToOne) == ["Claire", "Mochi"])
    }

    @Test func roundTripsAppleStylePeopleTagsWithExifToolAndFindings() async throws {
        let url = try Support.copy("ExifTool.jpg", as: "AppleExportedPeople.jpg")
        try await Support.exiftool.write(url, arguments: [
            "-XMP-iptcExt:PersonInImage=张三, Alice",
            "-XMP-mwg-rs:RegionName=张三, 李四",
            "-XMP-mwg-rs:RegionType=Face, Face",
        ])

        let sections = try await MetadataFile.load(url, exiftool: Support.exiftool)
        let people = PhotoPeople.extract(from: sections)
        // ExifTool.jpg already carries a read-only MediaJukebox:People tag ("Santa"); IPTC/MWG names appear first.
        #expect(people == ["张三", "Alice", "李四", "Santa"])

        let allFields = sections.flatMap(\.fields)
        let personField = try #require(allFields.first { $0.id.name == "PersonInImage" })
        let regionField = try #require(allFields.first { $0.id.name == "RegionName" })
        #expect(FieldCatalog.isCommon(personField))
        #expect(FieldCatalog.isCommon(regionField))

        let findings = Findings.analyze(sections)
        let peopleFinding = try #require(findings.first { $0.kind == .people })
        #expect(peopleFinding.fields.contains(personField.id))
        #expect(peopleFinding.fields.contains(regionField.id))
        #expect(peopleFinding.removable.contains(personField.id))
        #expect(peopleFinding.removable.contains(regionField.id))

        let plan = BatchPlanner.planRemoval(url: url, sections: sections, hasRemovableHistory: false, mode: .categories([.people], removeHistory: false))
        #expect(plan.changes.deletions.contains(personField.id))
        #expect(plan.changes.deletions.contains(regionField.id))
        _ = try await MetadataFile.save(url, plan.changes, exiftool: Support.exiftool)

        let after = try await MetadataFile.load(url, exiftool: Support.exiftool)
        let remainingPeople = PhotoPeople.extract(from: after)
        #expect(!remainingPeople.contains("张三"))
        #expect(!remainingPeople.contains("Alice"))
        #expect(!remainingPeople.contains("李四"))
        #expect(remainingPeople == ["Santa"])
    }

    @Test func readsCompanionXMPSidecarAndToleratesCorruptSidecar() async throws {
        let photoURL = try Support.copy("ExifTool.jpg", as: "PhotosSidecarTest.jpg")
        let sidecarURL = photoURL.deletingPathExtension().appendingPathExtension("xmp")
        let xmp = """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
            xmlns:dc="http://purl.org/dc/elements/1.1/">
           <Iptc4xmpExt:PersonInImage>
            <rdf:Bag>
             <rdf:li>林明</rdf:li>
             <rdf:li>Hannah</rdf:li>
            </rdf:Bag>
           </Iptc4xmpExt:PersonInImage>
           <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Weekend Trip</rdf:li></rdf:Alt></dc:title>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        try Data(xmp.utf8).write(to: sidecarURL)
        #expect(PhotoPeople.sidecarURL(for: photoURL) == sidecarURL)
        for ext in ["HIF", "RAF", "3fr", "FFF", "crw", "NRW", "rwl", "X3F"] {
            let cameraFile = photoURL.deletingPathExtension().appendingPathExtension(ext)
            #expect(PhotoPeople.sidecarURL(for: cameraFile) == sidecarURL)
        }
        #expect(PhotoPeople.sidecarURL(for: photoURL.appendingPathExtension("txt")) == nil)

        let sections = try await MetadataFile.load(photoURL, exiftool: Support.exiftool)
        let sidecarSection = try #require(sections.first { $0.title == PhotoPeople.sidecarSectionTitle })
        #expect(sidecarSection.isGroupDeletable == false)
        #expect(sidecarSection.fields.allSatisfy { !$0.isEditable && !$0.isDeletable })
        #expect(PhotoPeople.extract(from: sections) == ["林明", "Hannah", "Santa"])

        // Negative resilience case: a malformed/empty sidecar must never break loading the main photo.
        try Data("not valid xml <<<".utf8).write(to: sidecarURL)
        let recovered = try await MetadataFile.load(photoURL, exiftool: Support.exiftool)
        #expect(!recovered.isEmpty)
        #expect(PhotoPeople.extract(from: recovered) == ["Santa"])

        // Non-media files should never look up sidecars.
        #expect(PhotoPeople.sidecarURL(for: URL(fileURLWithPath: "/tmp/contract.pdf")) == nil)
    }

    @Test func fieldNamesAreCachedAndNonEmpty() async throws {
        let jpg = URL(fileURLWithPath: "/tmp/sample.jpg")
        let first = await MetadataFile.fieldNames(for: jpg, exiftool: Support.exiftool)
        let second = await MetadataFile.fieldNames(for: jpg, exiftool: Support.exiftool)
        #expect(!first.isEmpty)
        #expect(first == second)

        let docx = URL(fileURLWithPath: "/tmp/sample.docx")
        let officeNames = await MetadataFile.fieldNames(for: docx, exiftool: Support.exiftool)
        #expect(officeNames.contains("Author"))
        #expect(officeNames.contains("Title"))
    }
}
