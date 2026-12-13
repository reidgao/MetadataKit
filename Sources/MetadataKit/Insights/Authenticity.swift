import CoreGraphics
import Foundation
import ImageIO

/// A single deterministic authenticity / tamper / provenance signal found in a file.
public struct AuthenticitySignal: Identifiable, Hashable, Codable, Sendable {
    public enum Severity: String, Codable, Sendable, Comparable {
        case high, medium, info

        private var rank: Int {
            switch self {
            case .high: 3
            case .medium: 2
            case .info: 1
            }
        }
        public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rank < rhs.rank }
    }

    public enum Kind: String, Codable, Sendable {
        case fakeRedaction
        case thumbnailMismatch
        case hiddenRevisions
        case timestampAnomaly
        case authorMismatch
        case editingSoftware
        case c2paCredentials
        case aiGenerated
    }

    public let id: String
    public let kind: Kind
    public let severity: Severity
    public let title: String
    public let detail: String

    public init(kind: Kind, severity: Severity, title: String, detail: String) {
        self.id = "\(kind.rawValue):\(title)"
        self.kind = kind
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

/// Aggregated forensic / authenticity audit result for a file.
public struct AuthenticityReport: Equatable, Sendable {
    public let signals: [AuthenticitySignal]
    public let hasC2PA: Bool
    public let aiGenerator: String?
    public let thumbnailDivergence: Double?

    public init(
        signals: [AuthenticitySignal] = [],
        hasC2PA: Bool = false,
        aiGenerator: String? = nil,
        thumbnailDivergence: Double? = nil
    ) {
        self.signals = signals
        self.hasC2PA = hasC2PA
        self.aiGenerator = aiGenerator
        self.thumbnailDivergence = thumbnailDivergence
    }

    public var isEmpty: Bool { signals.isEmpty }
    public var highRiskCount: Int { signals.filter { $0.severity == .high }.count }
}

/// Deterministic tamper, post-processing, thumbnail mismatch, C2PA, and AI provenance detector.
public enum AuthenticityAnalyzer {
    private static let editorKeywords: [(token: String, label: String)] = [
        ("photoshop", "Adobe Photoshop"),
        ("lightroom", "Adobe Lightroom"),
        ("gimp", "GIMP"),
        ("affinity", "Affinity"),
        ("pixelmator", "Pixelmator"),
        ("acrobat", "Adobe Acrobat"),
        ("canva", "Canva"),
        ("figma", "Figma"),
        ("snapseed", "Snapseed"),
        ("facetune", "Facetune"),
        ("meitu", "Meitu"),
    ]

    private static let aiGeneratorPatterns: [(token: String, label: String)] = [
        ("midjourney", "Midjourney"),
        ("dall-e", "OpenAI DALL·E"),
        ("dall·e", "OpenAI DALL·E"),
        ("chatgpt", "OpenAI ChatGPT / GPT Image"),
        ("openai", "OpenAI"),
        ("firefly", "Adobe Firefly"),
        ("stable diffusion", "Stable Diffusion"),
        ("comfyui", "ComfyUI"),
        ("automatic1111", "Stable Diffusion (A1111)"),
        ("invokeai", "InvokeAI"),
        ("novelai", "NovelAI"),
        ("imagen", "Google Imagen"),
        ("ideogram", "Ideogram"),
        ("recraft", "Recraft"),
        ("black forest labs", "FLUX (Black Forest Labs)"),
        ("flux.1", "FLUX"),
        ("trainedalgorithmicmedia", "AI-Generated Media (IPTC DigitalSourceType)"),
        ("compositewithtrainedalgorithmicmedia", "AI-Edited Composite (IPTC DigitalSourceType)"),
    ]

    public static func analyze(
        url: URL,
        sections: [FieldSection],
        history: ChangeHistory?,
        embeddedPreview: Data? = nil,
        fakeRedactions: [FakeRedactionFinding] = []
    ) -> AuthenticityReport {
        var signals: [AuthenticitySignal] = []
        let fields = sections.flatMap(\.fields).filter { !$0.value.isEmpty }

        // 1. Fake redaction in PDF
        if !fakeRedactions.isEmpty {
            let pages = Set(fakeRedactions.map(\.page)).sorted().map(String.init).joined(separator: ", ")
            let sample = fakeRedactions.first?.coveredText ?? ""
            signals.append(AuthenticitySignal(
                kind: .fakeRedaction,
                severity: .high,
                title: "Selectable text hidden under black box",
                detail: "\(fakeRedactions.count) covered region(s) on page \(pages) still expose text (e.g. “\(sample)”)."
            ))
        }

        // 2. Embedded thumbnail vs main photo visual mismatch (detects cropped / edited photos)
        var divergence: ThumbnailDiff? = nil
        if let previewData = embeddedPreview,
           let diff = measureThumbnailDivergence(mainImageURL: url, thumbnailData: previewData) {
            divergence = diff
            if diff.aspectDelta > 0.08 || diff.pixelDelta > 0.11 || diff.maxTileDelta > 0.28 {
                let pct = Int((max(diff.pixelDelta, diff.maxTileDelta) * 100).rounded())
                signals.append(AuthenticitySignal(
                    kind: .thumbnailMismatch,
                    severity: .high,
                    title: "Embedded thumbnail differs from main image",
                    detail: "EXIF preview diverges by up to \(pct)% from the visible image (aspect diff \(String(format: "%.2f", diff.aspectDelta))) — likely cropped or retouched after capture."
                ))
            }
        }

        // 3. Recoverable revisions / tracked changes
        if let history, history.hasRecordedChanges {
            let desc = history.revisions > 1
                ? "\(history.revisions) embedded revisions and \(history.recordedChangeCount) recorded change(s) remain recoverable."
                : "\(history.recordedChangeCount) tracked change(s) or comment(s) remain inside the document."
            signals.append(AuthenticitySignal(
                kind: .hiddenRevisions,
                severity: .high,
                title: "Recoverable edit history embedded",
                detail: desc
            ))
        }

        // 4. Timestamp inversion anomalies
        if let anomaly = detectTimestampAnomaly(in: fields) {
            signals.append(AuthenticitySignal(
                kind: .timestampAnomaly,
                severity: .medium,
                title: "Timestamp inconsistency detected",
                detail: anomaly
            ))
        }

        // 5. Author != Last Modified By
        let creator = firstValue(in: fields, names: ["Author", "Creator", "Initial-creator"])
        let editor = firstValue(in: fields, names: ["LastModifiedBy", "LastSavedBy"])
        if let creator, let editor,
           creator.caseInsensitiveCompare(editor) != .orderedSame {
            signals.append(AuthenticitySignal(
                kind: .authorMismatch,
                severity: .medium,
                title: "Last editor differs from original author",
                detail: "Created by \(creator), last modified by \(editor)."
            ))
        }

        // 6. C2PA / Content Credentials & AI generation provenance
        let (hasC2PA, aiGen, aiEvidence) = detectProvenance(url: url, fields: fields)
        if let aiGen {
            signals.append(AuthenticitySignal(
                kind: .aiGenerated,
                severity: .medium,
                title: "AI generation or synthesis trace: \(aiGen)",
                detail: aiEvidence
            ))
        }
        if hasC2PA {
            signals.append(AuthenticitySignal(
                kind: .c2paCredentials,
                severity: .info,
                title: String(localized: "C2PA marker detected", bundle: MetadataError.messages),
                detail: String(localized: "The signature and issuer were not verified.", bundle: MetadataError.messages)
            ))
        }

        // 7. Post-processing editing software
        let softwareFields = fields.filter {
            ["Software", "CreatorTool", "Producer", "Application", "HistorySoftwareAgent"].contains($0.id.name)
        }
        for sf in softwareFields {
            let lower = sf.value.lowercased()
            if let match = editorKeywords.first(where: { lower.contains($0.token) }) {
                signals.append(AuthenticitySignal(
                    kind: .editingSoftware,
                    severity: .info,
                    title: "Processed with \(match.label)",
                    detail: "\(sf.id.name): \(sf.value)"
                ))
                break
            }
        }

        signals.sort { $0.severity > $1.severity }
        return AuthenticityReport(
            signals: signals,
            hasC2PA: hasC2PA,
            aiGenerator: aiGen,
            thumbnailDivergence: divergence?.pixelDelta
        )
    }

    // MARK: - Thumbnail Divergence

    private struct ThumbnailDiff {
        let aspectDelta: Double
        let pixelDelta: Double
        let maxTileDelta: Double
    }

    private static func measureThumbnailDivergence(mainImageURL: URL, thumbnailData: Data) -> ThumbnailDiff? {
        let sourceOpts: CFDictionary = [kCGImageSourceShouldCache: false] as CFDictionary
        let thumbOpts: CFDictionary = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: 256,
        ] as CFDictionary
        guard let mainSrc = CGImageSourceCreateWithURL(mainImageURL as CFURL, sourceOpts),
              let mainImg = CGImageSourceCreateThumbnailAtIndex(mainSrc, 0, thumbOpts),
              let thumbSrc = CGImageSourceCreateWithData(thumbnailData as CFData, sourceOpts),
              let thumbImg = CGImageSourceCreateThumbnailAtIndex(thumbSrc, 0, thumbOpts) else { return nil }

        let mainAspect = Double(mainImg.width) / max(1, Double(mainImg.height))
        let thumbAspect = Double(thumbImg.width) / max(1, Double(thumbImg.height))
        // Handle 90° rotated EXIF orientation gracefully by checking both aspect orientations.
        let aspectDelta = min(abs(mainAspect - thumbAspect), abs(mainAspect - (1.0 / max(0.01, thumbAspect))))

        let gridSize = 32
        guard let a = grayscaleGrid(mainImg, size: gridSize),
              let b = grayscaleGrid(thumbImg, size: gridSize),
              a.count == b.count, !a.isEmpty else { return nil }

        var sum = 0.0
        for i in 0..<a.count {
            sum += abs(Double(a[i]) - Double(b[i])) / 255.0
        }

        // Also inspect 4×4 local tiles (8×8 pixels each) so edge crops or covered corners stand out clearly.
        var maxTile = 0.0
        let tile = 8
        for ty in 0..<4 {
            for tx in 0..<4 {
                var tileSum = 0.0
                for dy in 0..<tile {
                    let row = (ty * tile + dy) * gridSize
                    for dx in 0..<tile {
                        let idx = row + tx * tile + dx
                        tileSum += abs(Double(a[idx]) - Double(b[idx])) / 255.0
                    }
                }
                maxTile = max(maxTile, tileSum / Double(tile * tile))
            }
        }

        return ThumbnailDiff(aspectDelta: aspectDelta, pixelDelta: sum / Double(a.count), maxTileDelta: maxTile)
    }

    private static func grayscaleGrid(_ image: CGImage, size: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: size * size)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
            space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pixels
    }

    // MARK: - Timestamp Anomaly

    private static func detectTimestampAnomaly(in fields: [Field]) -> String? {
        let orig = parseLooseDate(firstValue(in: fields, names: ["DateTimeOriginal"]))
        let created = parseLooseDate(firstValue(in: fields, names: ["CreateDate"]))
        let modified = parseLooseDate(firstValue(in: fields, names: ["ModifyDate"]))

        if let c = created, let m = modified, m.timeIntervalSince(c) < -60 {
            return "ModifyDate is earlier than CreateDate, which often indicates manual clock tampering or backdating."
        }
        if let o = orig, let c = created, c.timeIntervalSince(o) < -60 {
            return "CreateDate precedes DateTimeOriginal by more than a minute."
        }
        if let o = orig, let m = modified, m.timeIntervalSince(o) < -60 {
            return "ModifyDate precedes original capture DateTimeOriginal."
        }
        return nil
    }

    private static func parseLooseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.hasPrefix("0000") else { return nil }
        let digits = s.prefix(19)
        let formats = ["yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in formats {
            f.dateFormat = fmt
            if let d = f.date(from: String(digits)) { return d }
        }
        return nil
    }

    // MARK: - C2PA & AI Provenance

    private static func detectProvenance(url: URL, fields: [Field]) -> (hasC2PA: Bool, aiGenerator: String?, evidence: String) {
        var hasC2PA = false
        var aiGen: String? = nil
        var evidence = ""

        for field in fields {
            let gLower = field.id.group.lowercased()
            let nLower = field.id.name.lowercased()
            let vLower = field.value.lowercased()

            if gLower.contains("c2pa") || gLower.contains("jumb") || nLower.contains("c2pa") || vLower.contains("c2pa.actions") {
                hasC2PA = true
            }
            if aiGen == nil {
                if nLower == "parameters" && (vLower.contains("steps:") || vLower.contains("cfg scale:")) {
                    aiGen = "Stable Diffusion"
                    evidence = "Embedded generation parameters found in \(field.id.name)."
                } else if nLower == "workflow" && vLower.contains("\"class_type\"") {
                    aiGen = "ComfyUI"
                    evidence = "Embedded node workflow JSON found in \(field.id.name)."
                } else if let hit = aiGeneratorPatterns.first(where: { vLower.contains($0.token) }) {
                    aiGen = hit.label
                    let snippet = field.value.count > 90 ? String(field.value.prefix(90)) + "…" : field.value
                    evidence = "\(field.id.name): \(snippet)"
                }
            }
        }

        // Also inspect raw file header/trailer for C2PA JUMBF boxes (ExifTool may omit raw JUMBF markers on some formats).
        if !hasC2PA, let fh = try? FileHandle(forReadingFrom: url) {
            defer { try? fh.close() }
            let head = (try? fh.read(upToCount: 196_608)) ?? Data()
            if containsASCII(head, needle: "c2pa") || containsASCII(head, needle: "jumb") {
                hasC2PA = true
            }
            if aiGen == nil && containsASCII(head, needle: "trainedAlgorithmicMedia") {
                aiGen = "AI-Generated Media (C2PA / IPTC)"
                evidence = "Detected trainedAlgorithmicMedia assertion in file header."
            }
        }

        return (hasC2PA, aiGen, evidence)
    }

    private static func containsASCII(_ data: Data, needle: String) -> Bool {
        guard let needleData = needle.data(using: .utf8), !needleData.isEmpty else { return false }
        return data.range(of: needleData) != nil
    }

    private static func firstValue(in fields: [Field], names: [String]) -> String? {
        for name in names {
            if let f = fields.first(where: { $0.id.name == name && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return f.value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }
}
