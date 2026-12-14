import Foundation
import PDFKit
import Testing
@testable import MetadataKit

/// Further places a removed Info value can survive: indirect values and their older copies.
@Suite struct PDFRemovalReviewTests {
    private func expectGone(_ out: [UInt8], _ secrets: [String]) {
        let text = recoverable(out)
        for secret in secrets { #expect(!text.contains(secret), "\(secret) is still recoverable") }
    }

    /// The current Info keeps Author in an indirect string whose earlier revision held another value.
    @Test func olderCopiesOfAnIndirectInfoValueAreCleared() throws {
        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.object(4, "<</Author 5 0 R>>")
        a.object(5, "(Old Author)")
        a.table(trailer: "/Size 6/Root 1 0 R/Info 4 0 R")
        a.object(5, "(Current Author)")
        a.table(trailer: "/Size 6/Root 1 0 R/Info 4 0 R")

        let out = try PDFMetadata.write(a.bytes, info: [.removeAll], xmp: nil)
        expectGone(out, ["Old Author", "Current Author"])
        try expectStillAPDF(out)
    }

    /// An older Info dictionary kept its values in indirect strings that later revisions no longer use.
    @Test func indirectValuesOfAnOlderInfoAreCleared() throws {
        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.object(4, "<</Author 5 0 R/Producer 6 0 R>>")
        a.object(5, "(Old Author)")
        a.object(6, "(Old Producer)")
        a.table(trailer: "/Size 7/Root 1 0 R/Info 4 0 R")
        a.object(7, "<</Author(Current Author)>>")
        a.table(trailer: "/Size 8/Root 1 0 R/Info 7 0 R")

        let out = try PDFMetadata.write(a.bytes, info: [.removeAll], xmp: nil)
        expectGone(out, ["Old Author", "Old Producer", "Current Author"])
        try expectStillAPDF(out)
    }

    /// An older trailer held its Info dictionary directly.
    @Test func directInfoOfAnOlderTrailerIsCleared() throws {
        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.table(trailer: "/Size 4/Root 1 0 R/Info<</Author(Old Author)>>")
        a.object(4, "<</Author(Current Author)>>")
        a.table(trailer: "/Size 5/Root 1 0 R/Info 4 0 R")

        let out = try PDFMetadata.write(a.bytes, info: [.removeAll], xmp: nil)
        expectGone(out, ["Old Author", "Current Author"])
        try expectStillAPDF(out)
    }

    /// An indirect value an older Info shares with a live object keeps its current copy.
    @Test func liveValueSharedWithAnOlderInfoIsKept() throws {
        var a = PDFAssembler()
        a.object(1, "<</Type/Catalog/Pages 2 0 R/Lang 5 0 R>>")
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.object(4, "<</Title 5 0 R>>")
        a.object(5, "(en-US)")
        a.table(trailer: "/Size 6/Root 1 0 R/Info 4 0 R")
        a.object(6, "<</Author(Current Author)>>")
        a.table(trailer: "/Size 7/Root 1 0 R/Info 6 0 R")

        let out = try PDFMetadata.write(a.bytes, info: [.removeAll], xmp: nil)
        expectGone(out, ["Current Author"])
        #expect(try PDFFile(bytes: out).value(5) == .string(Array("en-US".utf8)))
        try expectStillAPDF(out)
    }

    /// The object stream the latest revision reads is never blanked as a superseded copy, even when its
    /// header disagrees with the cross-reference generation (readers locate objects by offset). The old
    /// Info inside it cannot be rewritten, so the write is refused instead of dropping the page.
    @Test func currentObjectStreamWithAMismatchedGenerationIsKept() throws {
        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.objectStream(4, holding: [(3, PDFAssembler.page), (5, "<</Author(Old Author)>>")])
        a.xrefStream(6, trailer: "/Size 7/Root 1 0 R/Info 5 0 R", compressed: [3: (4, 0), 5: (4, 1)])
        a.object(7, "<</Author(Current Author)>>")
        a.xrefStream(8, trailer: "/Size 9/Root 1 0 R/Info 7 0 R")
        var bytes = a.bytes
        let header = Array("4 0 obj".utf8)
        let at = try #require(PDFFile.find(header, in: bytes, from: 0, limit: bytes.count))
        bytes.replaceSubrange(at..<(at + header.count), with: Array("4 1 obj".utf8))
        #expect(PDFKit.PDFDocument(data: Data(bytes))?.pageCount == 1)

        #expect(throws: MetadataError.self) {
            try PDFMetadata.write(bytes, info: [.removeAll], xmp: nil)
        }
    }
}
