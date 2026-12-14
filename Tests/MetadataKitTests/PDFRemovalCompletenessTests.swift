import Foundation
import PDFKit
import Testing
@testable import MetadataKit

@Suite struct PDFRemovalCompletenessTests {
    /// The older Info dictionary sits in an object stream; a later revision moved Info to a plain object.
    @Test func oldInfoInsideAnObjectStreamIsCleared() throws {
        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.objectStream(4, holding: [(5, "<</Author(Old Author)/Producer(Old Producer)>>")])
        a.xrefStream(6, trailer: "/Size 7/Root 1 0 R/Info 5 0 R", compressed: [5: (4, 0)])
        a.object(7, "<</Author(Current Author)/Producer(Current Producer)>>")
        a.xrefStream(8, trailer: "/Size 9/Root 1 0 R/Info 7 0 R")
        #expect(recoverable(a.bytes).contains("Old Author"))

        let out = try PDFMetadata.write(a.bytes, info: [.removeAll], xmp: nil)
        let text = recoverable(out)
        for secret in ["Old Author", "Old Producer", "Current Author", "Current Producer"] {
            #expect(!text.contains(secret), "\(secret) is still recoverable")
        }
        try expectStillAPDF(out)
    }

    /// A later revision rewrote the object stream; the superseded stream copy still holds the old Info.
    @Test func supersededObjectStreamCopyIsCleared() throws {
        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.objectStream(4, holding: [(5, "<</Author(Old Author)/Producer(Old Producer)>>")])
        a.xrefStream(6, trailer: "/Size 7/Root 1 0 R/Info 5 0 R", compressed: [5: (4, 0)])
        a.objectStream(4, holding: [(5, "<</Author(Current Author)/Producer(Current Producer)>>")])
        a.xrefStream(7, trailer: "/Size 8/Root 1 0 R/Info 5 0 R", compressed: [5: (4, 0)])

        let out = try PDFMetadata.write(a.bytes, info: [.remove(tag: "Author"), .remove(tag: "Producer")], xmp: nil)
        let text = recoverable(out)
        for secret in ["Old Author", "Old Producer", "Current Author", "Current Producer"] {
            #expect(!text.contains(secret), "\(secret) is still recoverable")
        }
        try expectStillAPDF(out)
    }

    /// An older catalog pointed at a different XMP object, and the older Info object was freed later.
    @Test func olderMetadataObjectsAndFreedInfoAreCleared() throws {
        var a = PDFAssembler()
        a.object(1, "<</Type/Catalog/Pages 2 0 R/Metadata 4 0 R>>")
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.stream(4, dict: "/Type/Metadata/Subtype/XML", data: xmpPacket(creator: "Old Creator"))
        a.object(5, "<</Author(Old Author)>>")
        a.table(trailer: "/Size 6/Root 1 0 R/Info 5 0 R")
        a.object(1, "<</Type/Catalog/Pages 2 0 R/Metadata 6 0 R>>")
        a.stream(6, dict: "/Type/Metadata/Subtype/XML", data: xmpPacket(creator: "Current Creator"))
        a.object(7, "<</Author(Current Author)>>")
        a.table(trailer: "/Size 8/Root 1 0 R/Info 7 0 R", free: [5])

        let out = try PDFMetadata.write(a.bytes, info: [.removeAll], xmp: [])
        let text = recoverable(out)
        for secret in ["Old Creator", "Current Creator", "Old Author", "Current Author"] {
            #expect(!text.contains(secret), "\(secret) is still recoverable")
        }
        try expectStillAPDF(out)
    }
}
