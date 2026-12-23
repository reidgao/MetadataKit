import Foundation
import Testing
@testable import MetadataKit

struct BatchOperationsTests {
    private func photoSections() -> [FieldSection] {
        [
            FieldSection(title: "XMP-dc", fields: [
                Field(id: FieldID(group: "XMP-dc", name: "Title"), value: "Harbor", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "XMP-dc", name: "Creator"), value: "Mira", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "XMP-dc", name: "Rights"), value: "", isEditable: true, isDeletable: false),
            ], isGroupDeletable: true),
            FieldSection(title: "IFD0", fields: [
                Field(id: FieldID(group: "IFD0", name: "Make"), value: "FUJIFILM", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "IFD0", name: "Software"), value: "Lightroom", isEditable: true, isDeletable: true),
            ], isGroupDeletable: true),
            FieldSection(title: "GPS", fields: [
                Field(id: FieldID(group: "GPS", name: "GPSLatitude"), value: "44.34", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "GPS", name: "GPSLongitude"), value: "9.15", isEditable: true, isDeletable: true),
            ], isGroupDeletable: true),
            FieldSection(title: "System", fields: [
                Field(id: FieldID(group: "System", name: "FileSize"), value: "14 MB", isEditable: false, isDeletable: false),
            ], isGroupDeletable: false),
        ]
    }

    private func pdfSections() -> [FieldSection] {
        [
            FieldSection(title: "PDF", fields: [
                Field(id: FieldID(group: "PDF", name: "Title"), value: "Lease", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "Author"), value: "Lena", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "Creator"), value: "Microsoft Word", isEditable: true, isDeletable: true),
                Field(id: FieldID(group: "PDF", name: "PageCount"), value: "4", isEditable: false, isDeletable: false),
            ], isGroupDeletable: true),
        ]
    }

    @Test func batchRemoveAllTargetsDeletableGroupsOnly() {
        let url = URL(fileURLWithPath: "/tmp/harbor.jpg")
        let plan = BatchPlanner.planRemoval(url: url, sections: photoSections(), hasRemovableHistory: false, mode: .allMetadata(removeHistory: false))
        #expect(plan.changes.deletions.contains(FieldID(group: "XMP-dc", name: "all")))
        #expect(plan.changes.deletions.contains(FieldID(group: "IFD0", name: "all")))
        #expect(plan.changes.deletions.contains(FieldID(group: "GPS", name: "all")))
        #expect(!plan.changes.deletions.contains(FieldID(group: "System", name: "all")))
        #expect(plan.removalCount >= 6)
    }

    @Test func batchRemoveByCategoryTargetsLocationAndSoftwareOnly() {
        let url = URL(fileURLWithPath: "/tmp/harbor.jpg")
        let plan = BatchPlanner.planRemoval(url: url, sections: photoSections(), hasRemovableHistory: false, mode: .categories([.location, .software], removeHistory: false))
        #expect(plan.changes.deletions.contains(FieldID(group: "GPS", name: "all")))
        #expect(plan.changes.deletions.contains(FieldID(group: "IFD0", name: "Software")))
        #expect(!plan.changes.deletions.contains(FieldID(group: "XMP-dc", name: "Creator")))
        #expect(!plan.changes.deletions.contains(FieldID(group: "IFD0", name: "Make")))
    }

    @Test func templateSemanticMappingRespectsPDFCreatorAsSoftwareNotAuthor() {
        let template = MetadataTemplate(
            name: "Studio Delivery",
            rules: [
                TemplateRule(target: .semantic(.author), action: .set("Okafor Studio")),
                TemplateRule(target: .semantic(.copyright), action: .set("© 2026 Okafor Studio")),
            ],
            stripCategories: [.software],
            conflictPolicy: .overwrite
        )

        let pdfURL = URL(fileURLWithPath: "/tmp/lease.pdf")
        let pdfPlan = BatchPlanner.planTemplate(url: pdfURL, sections: pdfSections(), hasRemovableHistory: false, template: template)
        #expect(pdfPlan.changes.edits[FieldID(group: "PDF", name: "Author")] == "Okafor Studio")
        // PDF:Creator is software (Word), so .author must NOT overwrite it and .software strip MUST delete it.
        #expect(pdfPlan.changes.edits[FieldID(group: "PDF", name: "Creator")] == nil)
        #expect(pdfPlan.changes.deletions.contains(FieldID(group: "PDF", name: "Creator")))
        // PDF doesn't have XMP-dc:Rights yet, so semantic .copyright adds XMP-dc:Rights.
        #expect(pdfPlan.changes.additions.contains(NewField(name: "XMP-dc:Rights", value: "© 2026 Okafor Studio")))
    }

    @Test func templateFillEmptyOnlySkipsPopulatedFields() {
        let template = MetadataTemplate(
            name: "Fill Missing",
            rules: [
                TemplateRule(target: .semantic(.author), action: .set("New Author")),
                TemplateRule(target: .semantic(.copyright), action: .set("© 2026 Studio")),
            ],
            conflictPolicy: .fillEmptyOnly
        )

        let jpgURL = URL(fileURLWithPath: "/tmp/harbor.jpg")
        let plan = BatchPlanner.planTemplate(url: jpgURL, sections: photoSections(), hasRemovableHistory: false, template: template)
        // Creator already has "Mira" -> skipped; Rights is empty -> filled!
        #expect(plan.changes.edits[FieldID(group: "XMP-dc", name: "Creator")] == nil)
        #expect(plan.changes.edits[FieldID(group: "XMP-dc", name: "Rights")] == "© 2026 Studio")
    }

    @Test func explicitSetRuleWinsOverStripCategoryInSameTemplate() {
        let template = MetadataTemplate(
            name: "Anonymize to Brand",
            rules: [
                TemplateRule(target: .semantic(.author), action: .set("Brand Team")),
            ],
            stripCategories: [.people],
            conflictPolicy: .overwrite
        )

        let jpgURL = URL(fileURLWithPath: "/tmp/harbor.jpg")
        let plan = BatchPlanner.planTemplate(url: jpgURL, sections: photoSections(), hasRemovableHistory: false, template: template)
        #expect(plan.changes.edits[FieldID(group: "XMP-dc", name: "Creator")] == "Brand Team")
        #expect(!plan.changes.deletions.contains(FieldID(group: "XMP-dc", name: "Creator")))
    }

    @Test func extractTemplateCapturesEditablePopulatedFieldsAndRoundTripsJSON() throws {
        let extracted = MetadataTemplate.extract(from: photoSections(), pathExtension: "jpg", name: "From Harbor")
        #expect(extracted.name == "From Harbor")
        #expect(extracted.rules.contains(where: { $0.target == .semantic(.title) && $0.action == .set("Harbor") }))
        #expect(extracted.rules.contains(where: { $0.target == .semantic(.author) && $0.action == .set("Mira") }))
        #expect(!extracted.rules.contains(where: { $0.target == .semantic(.copyright) })) // empty field skipped

        let data = try JSONEncoder().encode(extracted)
        let decoded = try JSONDecoder().decode(MetadataTemplate.self, from: data)
        #expect(decoded == extracted)
    }

    @Test func batchRemoveSpecificFieldsMatchesOnlyRequestedTags() {
        let jpgURL = URL(fileURLWithPath: "/tmp/harbor.jpg")
        let plan = BatchPlanner.planRemoval(
            url: jpgURL,
            sections: photoSections(),
            hasRemovableHistory: false,
            mode: .specificFields(["Software", "Title"], removeHistory: false)
        )
        #expect(plan.changes.deletions == [FieldID(group: "IFD0", name: "Software"), FieldID(group: "XMP-dc", name: "Title")])
        #expect(plan.removalCount == 2)
    }
}
