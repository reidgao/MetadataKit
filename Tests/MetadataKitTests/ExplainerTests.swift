import Foundation
import FoundationModels
import Testing
@testable import MetadataKit

@Suite struct ExplainerTests {
    @Test func factsAreGroundedAndBounded() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        let sheet = FactSheet.make(fileName: "OOXML.docx", fields: FactSheet.prioritized(s), namer: \.label, budget: 3000)
        #expect(sheet.text.count < 3100)
        #expect(sheet.text.contains("Author: Jeff"))
        #expect(sheet.text.contains("Microsoft Macintosh Word"))
        #expect(Explainer.instructions(language: "Simplified Chinese").contains("Write the sentences in Simplified Chinese"))
    }

    /// Each interface language is named in English for the model, with its own name to fix the script.
    @Test(arguments: [
        ("en", "English"), ("zh-Hans", "Chinese, Simplified (简体中文)"), ("zh-Hant", "Chinese, Traditional (繁體中文)"), ("ja", "Japanese (日本語)"), ("ko", "Korean (한국어)"),
        ("de", "German (Deutsch)"), ("fr", "French (français)"), ("es", "Spanish (español)"),
    ])
    func languagesAreNamed(identifier: String, expected: String) {
        #expect(Explainer.languageName(for: Locale(identifier: identifier)) == expected)
    }

    /// An interface language the model cannot write falls back to English before the first attempt.
    @Test func unsupportedLanguageFallsBackToEnglish() {
        guard #available(macOS 26.0, *) else { return }
        #expect(Explainer.responseLanguage(for: Locale(identifier: "tlh")) == "English")
        if SystemLanguageModel.default.supportsLocale(Locale(identifier: "de")) {
            #expect(Explainer.responseLanguage(for: Locale(identifier: "de")) == "German (Deutsch)")
        }
    }

    @Test func unavailableModelReportsWhy() async throws {
        guard Explainer.availability() != .available else { return }
        let s = try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
        await #expect(throws: Explainer.Failure.unavailable(Explainer.availability())) {
            for try await _ in Explainer.overview(fileName: "ExifTool.jpg", sections: s, locale: Locale(identifier: "en"), namer: \.label) {}
        }
    }

    /// Decides between a shorter retry, an English retry and a message; checkable without the model.
    @Test func errorsAreClassified() throws {
        guard #available(macOS 26.0, *) else { return }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            #expect(Explainer.classify(LanguageModelError.contextSizeExceeded(.init(contextSize: 4096, tokenCount: 5000, debugDescription: ""))) == .tooLong)
            #expect(Explainer.classify(LanguageModelError.unsupportedLanguageOrLocale(.init(languageCode: "zh", debugDescription: ""))) == .language)
            #expect(Explainer.classify(LanguageModelError.refusal(.init(explanation: "", debugDescription: ""))) == .refused)
            #expect(Explainer.classify(LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: ""))) == .busy)
        }
        #endif
        let context = LanguageModelSession.GenerationError.Context(debugDescription: "")
        #expect(Explainer.classify(LanguageModelSession.GenerationError.exceededContextWindowSize(context)) == .tooLong)
        #expect(Explainer.classify(LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(context)) == .language)
        #expect(Explainer.classify(LanguageModelSession.GenerationError.assetsUnavailable(context)) == .notReady)
        #expect(Explainer.classify(CocoaError(.fileNoSuchFile)) == .other)
    }

    // MARK: Live, only once the on-device model is ready

    private static let live = Explainer.availability() == .available

    private static func photo() async throws -> [FieldSection] {
        try await MetadataFile.load(Support.fixture("ExifTool.jpg"), exiftool: Support.exiftool)
    }

    private static func show(_ title: String, _ reading: Reading) {
        print("LIVE \(title): \(reading.claims.count) kept, \(reading.dropped) dropped")
        for c in reading.claims { print("  [\(c.kind)] \(c.text)  <- \(c.sources.map { "\($0.id) \($0.field.id.name)=\($0.value)" })") }
    }

    @Test(.enabled(if: live), .timeLimit(.minutes(2)))
    func liveOverview() async throws {
        let s = try await Self.photo()
        var last = Overview()
        var updates = 0
        for try await partial in Explainer.overview(fileName: "ExifTool.jpg", sections: s, locale: Locale(identifier: "zh-Hans"), namer: \.label) {
            last = partial
            updates += 1
        }
        Self.show("summary", last.summary)
        Self.show("cautions", last.cautions)
        #expect(updates > 1, "results should stream")
        #expect(!last.summary.claims.isEmpty)
        #expect(last.summary.claims.allSatisfy { !$0.sources.isEmpty })
        let text = (last.summary.claims + last.cautions.claims).map(\.text).joined()
        #expect(!text.contains("菲尔"), "names are copied, not transliterated")
    }

    @Test(.enabled(if: live), .timeLimit(.minutes(2)))
    func liveHistory() async throws {
        let s = try await MetadataFile.load(Support.fixture("OOXML.docx"), exiftool: Support.exiftool)
        var last = Reading()
        for try await partial in Explainer.read(.history, fileName: "OOXML.docx", sections: s, locale: Locale(identifier: "zh-Hans"), namer: \.label) {
            last = partial
        }
        Self.show("history", last)
        #expect(last.claims.count >= 2)
        #expect(last.writing == nil)
    }

    @Test(.enabled(if: live), .timeLimit(.minutes(2)))
    func liveAnswers() async throws {
        let s = try await Self.photo()
        var answer = Answer()
        for try await partial in Explainer.answer("Which camera took this photo?", after: [], fileName: "ExifTool.jpg", sections: s,
                                                  locale: Locale(identifier: "zh-Hans"), namer: \.label) {
            answer = partial
        }
        Self.show("english camera answer", answer.reading)
        for try await partial in Explainer.answer("这张照片是用什么相机拍的？", after: [], fileName: "ExifTool.jpg", sections: s,
                                                  locale: Locale(identifier: "zh-Hans"), namer: \.label) {
            answer = partial
        }
        Self.show("camera answer", answer.reading)
        #expect(answer.answerable == true)
        #expect(answer.reading.claims.contains { $0.text.contains("FUJIFILM") || $0.text.contains("FinePix") })

        var unknown = Answer()
        for try await partial in Explainer.answer("拍照的人当天心情怎么样？", after: [], fileName: "ExifTool.jpg", sections: s,
                                                  locale: Locale(identifier: "zh-Hans"), namer: \.label) {
            unknown = partial
        }
        Self.show("unanswerable", unknown.reading)
        #expect(unknown.answerable == false, "the metadata says nothing about moods")
    }
}

/// Readings that see exact changes say exactly what changed.
@Suite struct EvidenceReadingTests {
    @Test func changesBecomeCitableFacts() throws {
        let history = try #require(ChangeHistory.read(Support.fixture("Edited.pdf")))
        let evidence = Evidence(history: history, details: [])
        let sheet = FactSheet.make(fileName: "Edited.pdf", fields: evidence.changes, namer: \.label, budget: 3000)
        #expect(sheet.text.contains("“Total: 1,000 USD” changed to “Total: 10,000 USD”"))
        #expect(sheet.text.contains("Revision 2"))
        #expect(sheet.text.contains("2 versions are saved"))
        let claim = Grounding.check(.init(text: "第 2 版把总额从 1,000 改成了 10,000。", kind: .fact, sources: ["F2"]),
                                    against: sheet, language: "zh-Hans")
        #expect(claim != nil || sheet.fact("F2")?.value.contains("10,000") == false)
        let title = try #require(sheet.facts.first { $0.value.contains("Draft invoice") })
        let translated = Grounding.check(.init(text: "标题从“草图发票”改成了“最终发票”。", kind: .fact, sources: [title.id]),
                                         against: sheet, language: "zh-Hans")
        #expect(translated == nil, "quoted text must stay as written")
        let quoted = Grounding.check(.init(text: "标题从“Draft invoice”改成了“Final invoice”。", kind: .fact, sources: [title.id]),
                                     against: sheet, language: "zh-Hans")
        #expect(quoted != nil)
        // A recorded change is already a statement: a reading that repeats it as written says what changed.
        let total = try #require(sheet.facts.first { $0.value.contains("“Total: 10,000 USD”") })
        let repeated = Grounding.check(.init(text: total.value, kind: .fact, sources: [total.id]), against: sheet, language: "en", bareValues: .drop)
        #expect(repeated?.text == total.value)
        let versions = try #require(sheet.facts.first { $0.field.id.group == "Revisions" })
        #expect(Grounding.check(.init(text: versions.value, kind: .fact, sources: [versions.id]), against: sheet, language: "en", bareValues: .drop) != nil)
    }

    @Test(.enabled(if: Explainer.availability() == .available), .timeLimit(.minutes(2)))
    func liveHistoryNamesTheExactChange() async throws {
        let url = Support.fixture("Edited.pdf")
        let s = try await MetadataFile.load(url, exiftool: Support.exiftool)
        let evidence = Evidence(history: ChangeHistory.read(url), details: Details.find(in: s))
        var last = Reading()
        for try await partial in Explainer.read(.history, fileName: "Edited.pdf", sections: s, evidence: evidence,
                                                locale: Locale(identifier: "zh-Hans"), namer: \.label) {
            last = partial
        }
        print("LIVE exact history: \(last.claims.count) kept, \(last.dropped) dropped")
        for c in last.claims { print("  [\(c.kind)] \(c.text)  <- \(c.sources.map(\.id))") }
        // A kept sentence that rests on a recorded change and names its new amount, however the number is written.
        #expect(last.claims.contains { claim in
            Grounding.numbers(in: claim.text).contains(10000) && claim.sources.contains { $0.field.id.group == Evidence.changeGroup }
        })
    }
}

