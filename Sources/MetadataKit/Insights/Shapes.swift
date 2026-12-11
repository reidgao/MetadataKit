import Foundation
import FoundationModels

/// A sentence as either engine delivers it, possibly still being written.
struct ClaimParts: Decodable, Sendable {
    var sources: [String]?
    var kind: String?
    var text: String?
}

struct OverviewParts: Decodable, Sendable {
    var summary: [ClaimParts]?
    var cautions: [ClaimParts]?
}

struct ReadingParts: Decodable, Sendable {
    var claims: [ClaimParts]?
}

struct SelectionParts: Decodable, Sendable {
    var relevant: [String]?
    var answers: Bool?
}

struct AnswerParts: Decodable, Sendable {
    var claims: [ClaimParts]?
}

/// One kind of response: its JSON schema for providers, and how Apple Intelligence streams it.
struct Shape<Parts: Decodable & Sendable>: Sendable {
    let name: String
    let schema: JSONValue
    /// Streams the response from the on-device model: instructions, prompt, maximum tokens, update.
    let apple: @Sendable (String, String, Int, (Parts, Bool) -> Void) async throws -> Void
}

enum Shapes {
    private static func string(_ description: String? = nil) -> JSONValue {
        .object([("type", .string("string"))] + (description.map { [("description", .string($0))] } ?? []))
    }

    private static func array(_ items: JSONValue, _ description: String) -> JSONValue {
        .object([("type", .string("array")), ("items", items), ("description", .string(description))])
    }

    private static func object(_ properties: [(String, JSONValue)]) -> JSONValue {
        .object([
            ("type", .string("object")),
            ("properties", .object(properties)),
            ("required", .array(properties.map { .string($0.0) })),
            ("additionalProperties", .bool(false)),
        ])
    }

    /// Sources come first, so the model picks its facts before it writes about them.
    static let claim = object([
        ("sources", array(string(), "IDs of the facts this sentence rests on, such as F3. At least one.")),
        ("kind", .object([("type", .string("string")), ("enum", .array([.string("fact"), .string("inference")])),
                          ("description", .string("fact when the cited facts say it directly; inference when it is a careful conclusion drawn from them."))])),
        ("text", string("One specific sentence, in the language the instructions name.")),
    ])

    static let overview = Shape<OverviewParts>(
        name: "overview",
        schema: object([
            ("summary", array(claim, "Three to five sentences on what the file is, who made it with which app or device, when, and where.")),
            ("cautions", array(claim, "Things worth knowing before sharing the file, each naming the exact value and why. Empty when nothing is sensitive.")),
        ]),
        apple: { instructions, prompt, maxTokens, update in
            guard #available(macOS 26.0, *) else { return }
            try await stream(GeneratedOverview.self, instructions, prompt, maxTokens) { partial, final in
                update(OverviewParts(summary: partial.summary?.map(parts), cautions: partial.cautions?.map(parts)), final)
            }
        })

    static let reading = Shape<ReadingParts>(
        name: "reading",
        schema: object([("claims", array(claim, "Two to eight sentences."))]),
        apple: { instructions, prompt, maxTokens, update in
            guard #available(macOS 26.0, *) else { return }
            try await stream(GeneratedReading.self, instructions, prompt, maxTokens) { partial, final in
                update(ReadingParts(claims: partial.claims?.map(parts)), final)
            }
        })

    static let selection = Shape<SelectionParts>(
        name: "selection",
        schema: object([
            ("relevant", array(string(), "IDs of the facts that answer the question, such as F3. Empty when none do.")),
            ("answers", .object([("type", .string("boolean")), ("description", .string("true only when the chosen facts directly answer the question."))])),
        ]),
        apple: { instructions, prompt, maxTokens, update in
            guard #available(macOS 26.0, *) else { return }
            try await stream(GeneratedSelection.self, instructions, prompt, maxTokens) { partial, final in
                update(SelectionParts(relevant: partial.relevant, answers: partial.answers), final)
            }
        })

    static let answer = Shape<AnswerParts>(
        name: "answer",
        schema: object([("claims", array(claim, "The answer, in one to three full sentences that name the values."))]),
        apple: { instructions, prompt, maxTokens, update in
            guard #available(macOS 26.0, *) else { return }
            try await stream(GeneratedAnswer.self, instructions, prompt, maxTokens) { partial, final in
                update(AnswerParts(claims: partial.claims?.map(parts)), final)
            }
        })

    @available(macOS 26.0, *)
    private static func parts(_ claim: GeneratedClaim.PartiallyGenerated) -> ClaimParts {
        ClaimParts(sources: claim.sources, kind: claim.kind.map { $0 == .inference ? "inference" : "fact" }, text: claim.text)
    }

    /// Streams one response from the on-device model; the last snapshot comes again with `final` set.
    @available(macOS 26.0, *)
    private static func stream<Content: Generable>(
        _ type: Content.Type, _ instructions: String, _ prompt: String, _ maxTokens: Int,
        _ update: (Content.PartiallyGenerated, Bool) -> Void
    ) async throws {
        let session = LanguageModelSession(model: .default, instructions: instructions)
        // Greedy decoding: the most likely wording, the same each time, with the least room to drift from the facts.
        let options: GenerationOptions
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: maxTokens)
        } else {
            options = GenerationOptions(temperature: 0, maximumResponseTokens: maxTokens)
        }
        #else
        options = GenerationOptions(temperature: 0, maximumResponseTokens: maxTokens)
        #endif
        var last: Content.PartiallyGenerated?
        for try await snapshot in session.streamResponse(to: prompt, generating: type, options: options) {
            try Task.checkCancellation()
            last = snapshot.content
            update(snapshot.content, false)
        }
        if let last { update(last, true) }
    }
}
