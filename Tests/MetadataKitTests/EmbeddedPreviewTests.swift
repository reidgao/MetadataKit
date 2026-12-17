import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MetadataKit

@Suite struct EmbeddedPreviewTests {
    @Test func compressedThumbnailHonorsInflatedLimit() throws {
        let zip = try ZipArchive(bytes: [UInt8](Data(contentsOf: Support.fixture("OOXML.docx"))))
        let content = [UInt8](repeating: 1, count: 4096)
        let bytes = try zip.patched(["docProps/thumbnail.jpeg": content])
        #expect(OOXML.thumbnailBytes(bytes, limit: content.count - 1) == nil)
        #expect(OOXML.thumbnailBytes(bytes, limit: content.count) == Data(content))
    }

    @Test func thinImageStillHasAnEdgeLimit() async throws {
        let url = try Support.copy("OOXML.docx")
        let zip = try ZipArchive(bytes: [UInt8](Data(contentsOf: url)))
        let field = Field(id: FieldID(group: "Summary", name: "Thumbnail"), value: "(Binary data 251 bytes)",
                          isEditable: false, isDeletable: true)
        for width in [8192, 8193] {
            let context = try #require(CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            let image = try #require(context.makeImage())
            let data = NSMutableData()
            let output = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, nil)
            try #require(CGImageDestinationFinalize(output))
            try Data(zip.patched(["docProps/thumbnail.jpeg": [UInt8](data as Data)])).write(to: url)
            let result = await MetadataFile.embeddedImage(url, field: field, exiftool: Support.exiftool)
            #expect((result != nil) == (width == 8192))
        }
    }
}
