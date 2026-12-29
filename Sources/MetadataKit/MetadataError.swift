import Foundation

/// Why reading or saving metadata failed.
///
/// `errorDescription` is the message shown to people, in the interface language (`Localizable.xcstrings`
/// in this package). Cases that carry a `detail` stand for internal failures people cannot act on: they share
/// one friendly message, and the English detail stays in the value for logs (`String(reflecting:)`).
public enum MetadataError: LocalizedError, Equatable {
    case signedPDF
    /// The signature covers comments and notes, but not the document's properties.
    case signedOffice
    case encryptedPDF
    /// Removing from this PDF would leave earlier copies of the values in the file, so nothing was written.
    case pdfRemovalUnverifiable
    /// PDF files have no place for tags of this group (EXIF, IPTC…).
    case pdfCannotStore(group: String)
    /// The Office document lacks the property stream this field would live in.
    case noPlaceToStore(field: String)
    case codePageLocked
    case notEditable(field: String)
    case invalidValue(field: String)
    case invalidDate(field: String)
    /// The text has characters the document's legacy code page cannot represent.
    case unencodable(field: String, codePage: Int)
    case controlCharacter(field: String)
    case structuredValue(field: String)
    case invalidTagName(String)
    /// ExifTool accepted the command but changed nothing.
    case formatCannotStore(fields: [String])
    /// ExifTool's own error and warning lines, which it only writes in English.
    case exiftool(String)
    case removeFailed(attribute: String, code: Int32)
    case writeFailed(file: String, code: Int32)
    /// Writing failed and so did putting the original back; a copy survives at `path`.
    case originalKept(path: String, reason: String)
    case unsupportedCompression(detail: String)
    case tooLarge(detail: String)
    case unsupportedStructure(detail: String)
    case malformed(detail: String)
    case unreadable(detail: String)
    /// Removing earlier versions would have changed what the document shows, so nothing was written.
    case historyWouldChangeContent

    public var errorDescription: String? { String(localized: message, bundle: Self.messages) }

    /// The bundle holding the translated messages.
    ///
    /// Resolves `MetadataKit_MetadataKit.bundle` safely instead of using SwiftPM's generated `Bundle.module`,
    /// which calls `fatalError` if the app bundle is moved/replaced while running or if a standalone CLI binary
    /// is invoked without the sidecar resource bundle. Falls back to `Bundle.main` (English default text).
    static let messages: Bundle = loadMessageBundle()

    private final class BundleAnchor {}

    static func loadMessageBundle(from explicitCandidates: [URL?]? = nil) -> Bundle {
        let bundleName = "MetadataKit_MetadataKit.bundle"
        let candidates: [URL?]
        if let explicitCandidates {
            candidates = explicitCandidates
        } else {
            var list: [URL?] = []
            #if DEBUG
            if let override = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"]
                ?? ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_URL"] {
                list.append(URL(fileURLWithPath: override))
            }
            #endif
            list.append(contentsOf: [
                Bundle.main.resourceURL,
                Bundle(for: BundleAnchor.self).resourceURL,
                Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent(),
                Bundle.main.bundleURL,
            ])
            candidates = list
        }
        for candidate in candidates {
            if let url = candidate?.appendingPathComponent(bundleName),
               let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return Bundle.main
    }

    /// The message's key and English text; resolve it against `messages`.
    var message: String.LocalizationValue {
        switch self {
        case .signedPDF: "This PDF is digitally signed. Changing it would break the signature."
        case .signedOffice: "This file is digitally signed. Removing its comments, notes and edit records would break the signature."
        case .encryptedPDF: "This PDF is encrypted. Save an unencrypted copy to edit its metadata."
        case .pdfRemovalUnverifiable:
            "Metadata couldn’t be removed from this PDF without leaving earlier copies in the file, so the file was left as it was."
        case .pdfCannotStore(let group): "PDF files can’t store \(group) tags."
        case .noPlaceToStore(let field): "This document has no place to store \(field)."
        case .codePageLocked: "CodePage can’t be changed without re-encoding the document."
        case .notEditable(let field): "\(field) can’t be edited."
        case .invalidValue(let field): "The value of \(field) isn’t valid."
        case .invalidDate(let field): "The value of \(field) isn’t a valid date."
        case .unencodable(let field, let codePage):
            "\(field) contains characters that this document’s encoding (code page \(String(codePage))) can’t store."
        case .controlCharacter(let field): "\(field) contains a control character that documents can’t store."
        case .structuredValue(let field): "\(field) holds structured data and can’t be replaced with text."
        case .invalidTagName(let name): "“\(name)” isn’t a valid tag name."
        case .formatCannotStore(let fields):
            "This file format can’t store \(ListFormatter.localizedString(byJoining: fields))."
        case .exiftool(let text): "ExifTool couldn’t process this file:\n\(text)"
        case .removeFailed(let attribute, let code): "\(attribute) couldn’t be removed: \(Self.reason(code))"
        case .writeFailed(let file, let code): "\(file) couldn’t be written: \(Self.reason(code))"
        case .originalKept(let path, let reason): "\(reason)\nThe original file was kept at \(path)."
        case .unsupportedCompression: "This file uses an unsupported compression method."
        case .tooLarge: "This file is too large to edit."
        case .unsupportedStructure: "This file uses an unsupported internal structure."
        case .malformed: "This file appears to be damaged, or its contents don’t match its type."
        case .unreadable: "This file can’t be read."
        case .historyWouldChangeContent:
            "Earlier versions couldn’t be removed without changing what the document shows, so the file was left as it was."
        }
    }

    /// The system's own wording for an errno value, in the interface language.
    private static func reason(_ code: Int32) -> String {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        return error.localizedFailureReason ?? error.localizedDescription
    }
}
