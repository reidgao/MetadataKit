import Foundation
import PDFKit
import Testing
@testable import MetadataKit

/// Assembles small PDFs revision by revision, so a test controls where every object and every
/// superseded copy lives (plain objects, object streams, classic tables or cross-reference streams).
struct PDFAssembler {
    private(set) var bytes: [UInt8] = Array("%PDF-1.7\n".utf8)
    private var pending: [Int: Int] = [:]
    private var lastXRef: Int?

    mutating func object(_ num: Int, _ body: String) { object(num, Array(body.utf8)) }

    mutating func object(_ num: Int, _ body: [UInt8]) {
        pending[num] = bytes.count
        bytes += Array("\(num) 0 obj\n".utf8) + body + Array("\nendobj\n".utf8)
    }

    mutating func stream(_ num: Int, dict: String, data: [UInt8]) {
        object(num, Array("<<\(dict)/Length \(data.count)>>\nstream\n".utf8) + data + Array("\nendstream".utf8))
    }

    /// An uncompressed object stream, so the raw bytes show what it holds.
    mutating func objectStream(_ num: Int, holding objects: [(num: Int, body: String)]) {
        var header = "", content = ""
        for o in objects {
            header += "\(o.num) \(content.utf8.count) "
            content += o.body + "\n"
        }
        stream(num, dict: "/Type/ObjStm/N \(objects.count)/First \(header.utf8.count)", data: Array((header + content).utf8))
    }

    /// A classic table listing the objects added since the previous section, and `free` numbers.
    mutating func table(trailer: String, free: [Int] = []) {
        var rows: [Int: String] = [:]
        for (n, off) in pending { rows[n] = String(format: "%010d 00000 n \n", off) }
        if lastXRef == nil { rows[0] = "0000000000 65535 f \n" }
        for n in free { rows[n] = "0000000000 00001 f \n" }
        let at = bytes.count
        var text = "xref\n"
        if rows.isEmpty { text += "0 0\n" }
        for (n, row) in rows.sorted(by: { $0.key < $1.key }) { text += "\(n) 1\n" + row }
        text += "trailer\n<<\(trailer)\(lastXRef.map { "/Prev \($0)" } ?? "")>>\nstartxref\n\(at)\n%%EOF\n"
        bytes += Array(text.utf8)
        pending = [:]
        lastXRef = at
    }

    /// Cross-reference stream `num` listing the objects added since the previous section, and
    /// `compressed` objects (number → object stream and index).
    mutating func xrefStream(_ num: Int, trailer: String, compressed: [Int: (stream: Int, index: Int)] = [:]) {
        let at = bytes.count
        pending[num] = at
        func row(_ type: UInt8, _ a: Int, _ b: Int) -> [UInt8] {
            [type] + (0..<4).reversed().map { UInt8(truncatingIfNeeded: a >> (8 * $0)) } + [UInt8(truncatingIfNeeded: b >> 8), UInt8(truncatingIfNeeded: b)]
        }
        var rows: [Int: [UInt8]] = [:]
        for (n, off) in pending { rows[n] = row(1, off, 0) }
        for (n, loc) in compressed { rows[n] = row(2, loc.stream, loc.index) }
        if lastXRef == nil { rows[0] = row(0, 0, 65535) }
        let sorted = rows.sorted { $0.key < $1.key }
        let index = sorted.map { "\($0.key) 1" }.joined(separator: " ")
        let data = sorted.flatMap(\.value)
        let dict = "<</Type/XRef/W[1 4 2]/Index[\(index)]\(trailer)\(lastXRef.map { "/Prev \($0)" } ?? "")/Length \(data.count)>>"
        bytes += Array("\(num) 0 obj\n\(dict)\nstream\n".utf8) + data + Array("\nendstream\nendobj\nstartxref\n\(at)\n%%EOF\n".utf8)
        pending = [:]
        lastXRef = at
    }

    static let catalog = "<</Type/Catalog/Pages 2 0 R>>"
    static let pages = "<</Type/Pages/Kids[3 0 R]/Count 1>>"
    static let page = "<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>"

    /// One save the way Word exports it: a complete table that marks a note and the object stream
    /// holding it free, then an empty table whose /XRefStm stream locates both.
    static func wordExport() -> PDFAssembler {
        var pdf = PDFAssembler()
        pdf.object(1, catalog)
        pdf.object(2, pages)
        pdf.object(3, "<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Annots[5 0 R]>>")
        pdf.object(4, "<</Title(Draft)>>")
        let container = pdf.bytes.count
        pdf.objectStream(6, holding: [(5, "<</Type/Annot/Subtype/Text/Rect[9 9 29 29]/Contents(Hidden note)>>")])
        let stream = pdf.bytes.count
        pdf.stream(7, dict: "/Type/XRef/Size 8/Index[5 2]/W[1 2 1]",
                   data: [2, 0, 6, 0, 1, UInt8(container >> 8), UInt8(container & 0xFF), 0])
        pdf.table(trailer: "/Size 8/Root 1 0 R/Info 4 0 R", free: [5, 6])
        pdf.table(trailer: "/Size 8/Root 1 0 R/Info 4 0 R/XRefStm \(stream)")
        return pdf
    }
}

/// The raw bytes plus every stream that inflates: what anyone could recover from the file.
func recoverable(_ b: [UInt8]) -> String {
    var out = b
    var from = 0
    let start = Array("stream\n".utf8), end = Array("endstream".utf8)
    while let s = PDFFile.find(start, in: b, from: from, limit: b.count),
          let e = PDFFile.find(end, in: b, from: s + start.count, limit: b.count) {
        if let inflated = try? Inflate.zlib(Array(b[(s + start.count)..<e])) { out += inflated }
        from = e + end.count
    }
    return String(decoding: out, as: UTF8.self)
}

func xmpPacket(creator: String) -> [UInt8] {
    Array("""
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:creator><rdf:Seq><rdf:li>\(creator)</rdf:li></rdf:Seq></dc:creator></rdf:Description>
        </rdf:RDF></x:xmpmeta>
        <?xpacket end="w"?>
        """.utf8)
}

func expectStillAPDF(_ bytes: [UInt8]) throws {
    _ = try PDFFile(bytes: bytes)
    #expect(PDFKit.PDFDocument(data: Data(bytes))?.pageCount == 1)
}
