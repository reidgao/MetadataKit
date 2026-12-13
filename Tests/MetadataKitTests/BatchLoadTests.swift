import Foundation
import Testing
@testable import MetadataKit

@Suite struct BatchLoadTests {
    @Test func loadBatchMatchesSingleLoadAcrossMixedFormatsAndSidecar() async throws {
        let jpg = try Support.copy("ExifTool.jpg", as: "BatchParityPhoto.jpg")
        let sidecar = jpg.deletingPathExtension().appendingPathExtension("xmp")
        let xmp = """
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
           <Iptc4xmpExt:PersonInImage>
            <rdf:Bag><rdf:li>陈明</rdf:li></rdf:Bag>
           </Iptc4xmpExt:PersonInImage>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        try Data(xmp.utf8).write(to: sidecar)

        let pdf = try Support.copy("PDF.pdf", as: "BatchParityDoc.pdf")
        let docx = try Support.copy("OOXML.docx", as: "BatchParityWord.docx")
        let urls = [jpg, pdf, docx]

        let batch = await MetadataFile.loadBatch(urls, exiftool: Support.exiftool)
        #expect(batch.count == urls.count)

        for url in urls {
            let single = try await MetadataFile.load(url, exiftool: Support.exiftool)
            let fromBatch = try #require(batch[url]).get()
            #expect(fromBatch.map(\.title) == single.map(\.title))
            #expect(fromBatch.map(\.isGroupDeletable) == single.map(\.isGroupDeletable))
            for (bSec, sSec) in zip(fromBatch, single) {
                #expect(bSec.fields == sSec.fields)
            }
        }

        let jpgSections = try #require(batch[jpg]).get()
        #expect(PhotoPeople.extract(from: jpgSections).contains("陈明"))
    }

    @Test func loadBatchIsolatesMissingAndUnreadableFiles() async throws {
        let valid1 = try Support.copy("ExifTool.jpg", as: "BatchHealthy1.jpg")
        let valid2 = try Support.copy("ExifTool.jpg", as: "BatchHealthy2.jpg")
        let missing = valid1.deletingLastPathComponent().appendingPathComponent("DoesNotExist_Batch.jpg")

        let results = await MetadataFile.loadBatch([valid1, missing, valid2], exiftool: Support.exiftool)
        #expect(results.count == 3)

        let ok1 = try #require(results[valid1]).get()
        let ok2 = try #require(results[valid2]).get()
        #expect(!ok1.isEmpty)
        #expect(!ok2.isEmpty)

        switch results[missing] {
        case .failure:
            break
        default:
            Issue.record("Expected missing file in batch to report .failure without breaking sibling files")
        }
    }

    @Test func parallelBatchScanReadsMultipleChunksConcurrently() async throws {
        var urls: [URL] = []
        for i in 0..<64 {
            urls.append(try Support.copy("ExifTool.jpg", as: "ParallelScan_\(i).jpg"))
        }

        let chunks = stride(from: 0, to: urls.count, by: 16).map { start in
            Array(urls[start..<min(start + 16, urls.count)])
        }

        var loadedCount = 0
        await withTaskGroup(of: Int.self) { group in
            for chunk in chunks {
                group.addTask {
                    let res = await MetadataFile.loadBatch(chunk, exiftool: Support.exiftool)
                    return res.values.filter {
                        if case .success(let sections) = $0 { return !sections.isEmpty }
                        return false
                    }.count
                }
            }
            for await count in group {
                loadedCount += count
            }
        }
        #expect(loadedCount == 64)
    }

    @Test func fastScanPreservesPeopleAndStandardMetadata() async throws {
        let jpg = try Support.copy("ExifTool.jpg", as: "FastScanPhoto.jpg")
        let pdf = try Support.copy("PDF.pdf", as: "FastScanDoc.pdf")

        let standard = await MetadataFile.loadBatch([jpg, pdf], exiftool: Support.exiftool, fastScan: false)
        let fast = await MetadataFile.loadBatch([jpg, pdf], exiftool: Support.exiftool, fastScan: true)

        let stdJpg = try #require(standard[jpg]).get()
        let fastJpg = try #require(fast[jpg]).get()
        #expect(PhotoPeople.extract(from: fastJpg) == PhotoPeople.extract(from: stdJpg))
        #expect(Findings.analyze(fastJpg).map(\.kind) == Findings.analyze(stdJpg).map(\.kind))

        let fastPdf = try #require(fast[pdf]).get()
        #expect(!fastPdf.isEmpty)
    }

    @Test func exifToolRuntimeWorkerScalingAndClamping() async throws {
        let script = Support.exiftoolScript
        let tool = ExifTool(script: script, maxProcesses: 2)
        #expect(await tool.currentMaxProcesses() == 2)

        await tool.setMaxProcesses(0)
        #expect(await tool.currentMaxProcesses() == 1)

        await tool.setMaxProcesses(999)
        #expect(await tool.currentMaxProcesses() == 64)

        await tool.setMaxProcesses(4)
        #expect(await tool.currentMaxProcesses() == 4)
        await tool.prewarm(workers: 2)

        let jpg = try Support.copy("ExifTool.jpg", as: "RuntimeScale.jpg")
        let loaded = try await MetadataFile.load(jpg, exiftool: tool)
        #expect(!loaded.isEmpty)

        // Lowering worker limit gracefully trims idle processes without breaking subsequent reads.
        await tool.setMaxProcesses(1)
        #expect(await tool.currentMaxProcesses() == 1)
        let loadedAgain = try await MetadataFile.load(jpg, exiftool: tool)
        #expect(loadedAgain.map(\.title) == loaded.map(\.title))
    }

    @Test func fieldSectionsAndChangeHistoryCodableRoundTrip() throws {
        let sections = [
            FieldSection(
                title: "XMP-iptcExt",
                fields: [
                    Field(id: FieldID(group: "XMP-iptcExt", name: "PersonInImage"), value: "Alice, Bob", isEditable: true, isDeletable: true),
                    Field(id: FieldID(group: "EXIF", name: "DateTimeOriginal"), value: "2026-08-14 10:20:30", isEditable: true, isDeletable: true, kind: .date),
                ],
                isGroupDeletable: true
            )
        ]
        let history = ChangeHistory(
            revisions: 2,
            changes: [
                Change(id: 0, kind: .text, revision: 2, place: "1", before: "Draft", after: "Final", author: "Alice", date: Date(timeIntervalSince1970: 1_700_000_000))
            ]
        )

        struct Bundle: Codable, Equatable {
            let sections: [FieldSection]
            let history: ChangeHistory?
        }

        let original = Bundle(sections: sections, history: history)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Bundle.self, from: data)
        #expect(decoded == original)
    }

    @Test func videoBatchScanSkipsMediaDataPayloadWhileKeepingQuickTimeMetadata() async throws {
        // Minimal valid MP4 with ftyp + 64 KiB mdat payload + minimal moov/mvhd atom.
        func atom(_ fourcc: String, payload: Data) -> Data {
            var d = Data()
            var len = UInt32(8 + payload.count).bigEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(contentsOf: fourcc.utf8)
            d.append(payload)
            return d
        }
        var ftypPayload = Data("isom".utf8)
        ftypPayload.append(contentsOf: [0, 0, 2, 0])
        ftypPayload.append(contentsOf: "isommp42".utf8)

        var mvhd = Data(repeating: 0, count: 100)
        // timescale = 1000 at offset 12, duration = 5000 at offset 16 (5.0s)
        var ts = UInt32(1000).bigEndian
        var dur = UInt32(5000).bigEndian
        withUnsafeBytes(of: &ts) { mvhd.replaceSubrange(12..<16, with: $0) }
        withUnsafeBytes(of: &dur) { mvhd.replaceSubrange(16..<20, with: $0) }

        let mp4Data = atom("ftyp", payload: ftypPayload)
            + atom("mdat", payload: Data(repeating: 0xAA, count: 65_536))
            + atom("moov", payload: atom("mvhd", payload: mvhd))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp4 = dir.appendingPathComponent("clip.mp4")
        try mp4Data.write(to: mp4)

        let res = await MetadataFile.loadBatch([mp4], exiftool: Support.exiftool, fastScan: true)
        let sections = try #require(res[mp4]).get()
        let allNames = Set(sections.flatMap(\.fields).map(\.id.name))
        #expect(!allNames.contains("MediaData"))
        #expect(allNames.contains("Duration") || allNames.contains("MajorBrand"))
    }

    @Test func cancellingInFlightBatchScanTerminatesQuicklyWithoutPoisoningWorkerPool() async throws {
        let tool = ExifTool(script: Support.exiftoolScript, maxProcesses: 2)
        var urls: [URL] = []
        for i in 0..<48 {
            urls.append(try Support.copy("ExifTool.jpg", as: "CancelTest_\(i).jpg"))
        }

        let batchURLs = urls
        let firstURL = try #require(batchURLs.first)
        let task = Task {
            await MetadataFile.loadBatch(batchURLs, exiftool: tool, fastScan: true)
        }
        try? await Task.sleep(for: .milliseconds(25))
        task.cancel()
        _ = await task.value

        // Subsequent normal read must succeed cleanly on a fresh worker.
        let healthy = try await MetadataFile.load(firstURL, exiftool: tool)
        #expect(!healthy.isEmpty)
    }
}
