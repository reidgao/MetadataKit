import Foundation
import Testing
@testable import MetadataKit

@Suite struct BatchLoadTests {
    /// A local worker with deterministic response sizes, independent of ExifTool version.
    private func fixtureWorker() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // Keep the actual writable-tag checker beside the stubbed command worker.
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("lib"),
            withDestinationURL: Support.exiftoolScript.deletingLastPathComponent().appendingPathComponent("lib"))
        let url = folder.appendingPathComponent("worker.pl")
        let worker = #"""
        $| = 1;
        my @paths;
        while (<STDIN>) {
            chomp;
            s/^#\[CSTR\]//;
            push @paths, $_ if m{^/};
            next unless /^-execute(\d+)$/;
            my $id = $1;
            if (grep { $_ eq "/err" } @paths) {
                print STDERR "e" x (300 * 1024);
            } elsif (grep { $_ eq "/cover" } @paths) {
                print "c" x ((8 << 20) + 1);
            } elsif (@paths) {
                my @rows;
                for my $path (@paths) {
                    my $value = $path =~ /large/ ? ("a" x (2 << 20)) : "ok";
                    push @rows, qq|{"SourceFile":"$path","XMP:Title":"$value"}|;
                }
                print "[", join(",", @rows), "]";
            } else {
                print "tags";
            }
            print STDERR "{status$id:0}\n";
            print "{ready$id}\n";
            @paths = ();
        }
        """#
        try Data(worker.utf8).write(to: url)
        return url
    }

    @Test func outputLimitsRejectEitherPipeAndRecycleTheWorker() async throws {
        let script = try fixtureWorker()
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let process = ExifToolProcess(arguments: ExifToolProcess.workerArguments(script: script))
        for args in [["-listw"], ["/err"]] {
            do {
                _ = try await process.run(args, cancellable: true, outputLimit: args.first == "/err" ? 1024 : 3)
                Issue.record("Over-limit worker response accepted")
            } catch MetadataError.tooLarge {}
            let exact = try await process.run(["-listw"], outputLimit: 4)
            #expect(exact.out == Data("tags".utf8))
        }
        let tool = ExifTool(script: script, maxProcesses: 1)
        let cover = await tool.binary(URL(fileURLWithPath: "/cover"), tag: "Picture")
        #expect(cover == nil)
        #expect(try await tool.version() == "tags")
    }

    @Test func individualRetriesShareTheChunkBudgetAndKeepSmallNeighbors() async throws {
        let script = try fixtureWorker()
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let tool = ExifTool(script: script, maxProcesses: 1)
        let first = URL(fileURLWithPath: "/large1")
        let second = URL(fileURLWithPath: "/large2")
        let small = URL(fileURLWithPath: "/small")
        for readOnly in [false, true] {
            let batch = await tool.readBatch([first, second, small], readOnly: readOnly)
            let kept = try #require(batch[first]).get()
            #expect(kept.first?.value.utf8.count == 2 << 20)
            guard case .failure(MetadataError.tooLarge) = batch[second] else {
                Issue.record("Retry escaped the aggregate budget")
                continue
            }
            let neighbor = try #require(batch[small]).get()
            #expect(neighbor.first?.value == "ok")
        }
    }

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

        try Data().write(to: sidecar)
        let damaged = await MetadataFile.loadBatch([jpg, pdf], exiftool: Support.exiftool)
        let single = try await MetadataFile.load(jpg, exiftool: Support.exiftool)
        let grouped = try #require(damaged[jpg]).get()
        #expect(grouped == single)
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
        #expect(Support.value(fastJpg, "CanonRaw_0x1026", group: "CIFF") == "4 0 2")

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

    @Test func videoAndMixedScansKeepUnknownTagsAndSkipOnlyMediaData() async throws {
        // QuickTime stores ©uid as a four-byte code with a single 0xa9 byte.
        func atom(_ fourcc: String, payload: Data) throws -> Data {
            var d = Data()
            var len = UInt32(8 + payload.count).bigEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(try #require(fourcc.data(using: .isoLatin1)))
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

        // Both the movie header and the identifier follow the media payload.
        let userData = try atom("udta", payload: atom("©uid", payload: Data("device-identifier".utf8)))
        let mp4Data = try atom("ftyp", payload: ftypPayload)
            + atom("mdat", payload: Data(repeating: 0xAA, count: 65_536))
            + atom("moov", payload: atom("mvhd", payload: mvhd) + userData)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mp4 = dir.appendingPathComponent("clip.mp4")
        try mp4Data.write(to: mp4)

        func checkVideo(_ sections: [FieldSection]) {
            #expect(Support.value(sections, "MediaData") == nil)
            #expect(Support.value(sections, "MediaDataSize") == "65536")
            #expect(Support.value(sections, "Duration") != nil)
            let uid = FieldID(group: "UserData", name: "UserData_uid")
            let identifiers = Findings.analyze(sections).first { $0.kind == .identifiers }
            #expect(identifiers?.permanent.contains(uid) == true)
        }

        checkVideo(try await MetadataFile.load(mp4, exiftool: Support.exiftool, strict: true))
        let jpg = Support.fixture("ExifTool.jpg")
        for fastScan in [false, true] {
            let single = await MetadataFile.loadBatch([mp4], exiftool: Support.exiftool, fastScan: fastScan)
            checkVideo(try #require(single[mp4]).get())
            let mixed = await MetadataFile.loadBatch([mp4, jpg], exiftool: Support.exiftool, fastScan: fastScan)
            checkVideo(try #require(mixed[mp4]).get())
            let photo = try #require(mixed[jpg]).get()
            #expect(Support.value(photo, "CanonRaw_0x1026", group: "CIFF") == "4 0 2")
            // This fixture's second IPTC record is in the trailer skipped by -fast.
            if !fastScan {
                #expect(Support.value(photo, "IPTC_ApplicationRecord_183", group: "IPTC2") == "CP_2")
            }
        }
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
