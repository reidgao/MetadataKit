import Foundation
import Testing
@testable import MetadataKit

private let samples: [MetadataError] = [
    .signedPDF, .signedOffice, .encryptedPDF, .pdfRemovalUnverifiable, .pdfCannotStore(group: "EXIF"), .noPlaceToStore(field: "Company"), .codePageLocked,
    .notEditable(field: "Title"), .invalidValue(field: "Pages"), .invalidDate(field: "Created"),
    .unencodable(field: "Title", codePage: 1252), .controlCharacter(field: "Title"), .structuredValue(field: "Keywords"),
    .invalidTagName("a b"), .formatCannotStore(fields: ["Artist"]), .exiftool("Warning: x"),
    .removeFailed(attribute: "Quarantine", code: EPERM), .writeFailed(file: "a.pdf", code: EACCES),
    .originalKept(path: "/tmp/a.pdf", reason: "Disk full"), .unsupportedCompression(detail: "LZW"),
    .tooLarge(detail: "ZIP64"), .unsupportedStructure(detail: "XML encoding"), .malformed(detail: "Corrupt ZIP entry"),
    .unreadable(detail: "No output"), .historyWouldChangeContent,
]

/// Fails to compile when a case is added, so `samples` has to be extended with it.
private func covered(_ e: MetadataError) {
    switch e {
    case .signedPDF, .signedOffice, .encryptedPDF, .pdfRemovalUnverifiable, .pdfCannotStore, .noPlaceToStore, .codePageLocked, .notEditable, .invalidValue,
         .invalidDate, .unencodable, .controlCharacter, .structuredValue, .invalidTagName, .formatCannotStore,
         .exiftool, .removeFailed, .writeFailed, .originalKept, .unsupportedCompression, .tooLarge,
         .unsupportedStructure, .malformed, .unreadable, .historyWouldChangeContent: break
    }
}

private func text(_ e: MetadataError, in language: String) -> String {
    String(localized: LocalizedStringResource(
        e.message, locale: Locale(identifier: language), bundle: .atURL(MetadataError.messages.bundleURL)))
}

struct ErrorLocalizationTests {
    @Test("Every error message is translated into every interface language",
          arguments: ["zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"])
    func translated(language: String) {
        for e in samples {
            covered(e)
            let english = text(e, in: "en")
            let translated = text(e, in: language)
            #expect(translated != english, "\(e) is not translated into \(language)")
            #expect(!translated.contains("%"), "\(e) left a format specifier in \(language): \(translated)")
        }
    }

    @Test func argumentsAppearInEveryLanguage() {
        for language in ["en", "zh-Hans", "de", "ja"] {
            let message = text(.unencodable(field: "Title", codePage: 1252), in: language)
            #expect(message.contains("Title") && message.contains("1252"), "\(language): \(message)")
        }
    }

    @Test func internalDetailStaysOutOfTheMessageButInTheLog() {
        let error = MetadataError.malformed(detail: "Corrupt ZIP entry")
        #expect(error.errorDescription?.contains("ZIP") == false)
        #expect(String(reflecting: error).contains("Corrupt ZIP entry"))
    }

    @Test func exiftoolTextIsPassedThrough() {
        #expect(text(.exiftool("Warning: Bad IFD0 directory"), in: "de").hasSuffix("\nWarning: Bad IFD0 directory"))
    }

    @Test func missingResourceBundleFallsBackGracefullyInsteadOfCrashing() {
        let missing = URL(fileURLWithPath: "/nonexistent/deleted-app-bundle-\(UUID().uuidString)")
        let fallback = MetadataError.loadMessageBundle(from: [missing])
        #expect(fallback == Bundle.main)
        let message = String(localized: MetadataError.signedPDF.message, bundle: fallback)
        #expect(message.contains("digitally signed"))
    }

    @Test func missingExifToolScriptThrowsCleanMetadataError() async {
        let missingTool = ExifTool(script: URL(fileURLWithPath: "/nonexistent/exiftool-\(UUID().uuidString)"))
        do {
            _ = try await missingTool.read(URL(fileURLWithPath: "/tmp/any.jpg"))
            Issue.record("Expected MetadataError.exiftool when script path is missing")
        } catch let error as MetadataError {
            #expect(error.errorDescription?.contains("ExifTool") == true)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}
