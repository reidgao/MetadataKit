import Foundation
import Testing
@testable import MetadataKit

@Suite struct PDFResourceBoundsTests {
    /// A few KB of compressed cross-reference streams that each claim two million entries.
    @Test func xrefStreamAmplificationIsBounded() throws {
        let rows = try Deflate.zlib([UInt8](repeating: 0, count: 2_000_000))
        var bytes = Array("%PDF-1.7\n".utf8)
        var prev: Int?
        for k in 0..<3 {
            let at = bytes.count
            let dict = "<</Type/XRef/W[1 0 0]/Index[0 2000000]/Size 2000000/Root 1 0 R/Filter/FlateDecode/Length \(rows.count)"
                + (prev.map { "/Prev \($0)" } ?? "") + ">>"
            bytes += Array("\(10 + k) 0 obj\n\(dict)\nstream\n".utf8) + rows + Array("\nendstream\nendobj\n".utf8)
            prev = at
        }
        bytes += Array("startxref\n\(prev ?? 0)\n%%EOF\n".utf8)
        #expect(bytes.count < 64 << 10)

        do {
            _ = try PDFFile(bytes: bytes)
            Issue.record("A small file must not expand into millions of cross-reference entries")
        } catch MetadataError.tooLarge {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func predictorColumnsBeyondTheDataAreRejected() throws {
        #expect(throws: MetadataError.self) {
            try Inflate.unpredict([2, 1, 2], columns: 1_000, colors: 4, bits: 16)
        }
        #expect(try Inflate.unpredict([], columns: 4, colors: 1, bits: 8).isEmpty)
        #expect(try Inflate.unpredict([2, 1, 2, 3, 4], columns: 4, colors: 1, bits: 8) == [1, 2, 3, 4])

        var a = PDFAssembler()
        a.object(1, PDFAssembler.catalog)
        a.object(2, PDFAssembler.pages)
        a.object(3, PDFAssembler.page)
        a.table(trailer: "/Size 4/Root 1 0 R")
        let doc = try PDFFile(bytes: a.bytes)
        var p = PDFParser(Array("<</Filter/FlateDecode/DecodeParms<</Predictor 12/Columns 5/Colors 4/BitsPerComponent 16>>>>".utf8))
        let dict = try p.dictionary()
        #expect(throws: MetadataError.self) {
            try doc.decode(try Deflate.zlib([2, 1, 2, 3, 4]), dict: dict)
        }
    }
}
