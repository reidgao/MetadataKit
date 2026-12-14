import Foundation
import Testing
@testable import MetadataKit

/// Answers requests from canned responses, by host, and remembers what was asked.
final class Stub: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data) -> (Int, String)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var seen: [String: [(URLRequest, Data)]] = [:]

    static func on(_ host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler; seen[host] = [] }
    }

    static func requests(_ host: String) -> [(URLRequest, Data)] { lock.withLock { seen[host] ?? [] } }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let host = request.url?.host() ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.seen[host, default: []].append((request, body))
            return Self.handlers[host]
        }
        let (status, text) = handler?(request, body) ?? (404, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

private func json(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }

@Suite struct ProviderTests {
    private static func model(_ provider: AIProvider, host: String, model: String = "test-model", key: String = "sk-test") -> RemoteModel {
        RemoteModel(provider: provider, baseURL: URL(string: "https://\(host)/v1")!, apiKey: key, model: model, session: Stub.session)
    }

    @Test func credentialsRequireSecureTransport() async throws {
        for raw in ["http://api.example.com", "https://user@example.com", "https://example.com/?key=secret", "file:///tmp"] {
            let url = try #require(URL(string: raw))
            #expect(!RemoteModel.permits(url))
            let remote = RemoteModel(provider: .openAI, baseURL: url, apiKey: "example", model: "m", session: Stub.session)
            await #expect(throws: RemoteError.invalidResponse) { try await RemoteClient.models(remote) }
        }
        for raw in ["http://localhost:8080/v1", "http://127.0.0.1", "https://example.com/v1"] {
            #expect(RemoteModel.permits(try #require(URL(string: raw))))
        }
    }

    private static let schema = Shapes.reading.schema

    @Test func openAIAsksForStrictJSONAndReadsFencedReplies() async throws {
        Stub.on("openai.test") { _, _ in
            (200, #"{"choices":[{"message":{"content":"```json\n{\"claims\":[]}\n```"},"finish_reason":"stop"}]}"#)
        }
        let data = try await RemoteClient.respond(Self.model(.openAI, host: "openai.test"), instructions: "rules", prompt: "facts",
                                                  schemaName: "reading", schema: Self.schema)
        #expect(json(data)["claims"] != nil)
        let (request, body) = try #require(Stub.requests("openai.test").first)
        #expect(request.url?.path == "/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let sent = json(body)
        #expect(sent["model"] as? String == "test-model")
        let format = try #require(sent["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        #expect((format["json_schema"] as? [String: Any])?["strict"] as? Bool == true)
        let system = ((sent["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ""
        #expect(system.hasPrefix("rules") && system.contains("JSON schema"))
    }

    @Test func servicesWithoutSchemasGetAPlainJSONObject() async throws {
        Stub.on("glm.test") { _, body in
            let format = (json(body)["response_format"] as? [String: Any])?["type"] as? String
            return format == "json_schema"
                ? (400, #"{"error":{"message":"response_format json_schema is not supported"}}"#)
                : (200, #"{"choices":[{"message":{"content":"{\"claims\":[]}"},"finish_reason":"stop"}]}"#)
        }
        _ = try await RemoteClient.respond(Self.model(.zai, host: "glm.test"), instructions: "", prompt: "", schemaName: "reading", schema: Self.schema)
        let formats = Stub.requests("glm.test").map { (json($0.1)["response_format"] as? [String: Any])?["type"] as? String }
        #expect(formats == ["json_schema", "json_object"])
    }

    @Test func openRouterNamesTheCallingAppOnlyWhenGivenOne() async throws {
        Stub.on("router.test") { _, _ in (200, #"{"data":[]}"#) }
        let named = RemoteModel(provider: .openRouter, baseURL: URL(string: "https://router.test/v1")!, apiKey: "k", model: "m",
                                appName: "Example App", session: Stub.session)
        _ = try await RemoteClient.models(named)
        _ = try await RemoteClient.models(Self.model(.openRouter, host: "router.test"))
        let titles = Stub.requests("router.test").map { $0.0.value(forHTTPHeaderField: "X-Title") }
        #expect(titles == ["Example App", nil])
    }

    @Test func localServersNeedNoKey() async throws {
        Stub.on("ollama.test") { _, _ in (200, #"{"choices":[{"message":{"content":"{\"claims\":[]}"}}]}"#) }
        _ = try await RemoteClient.respond(Self.model(.custom, host: "ollama.test", key: ""), instructions: "", prompt: "", schemaName: "r", schema: Self.schema)
        #expect(Stub.requests("ollama.test").first?.0.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func anthropicUsesMessagesWithStructuredOutputAndFallbacks() async throws {
        Stub.on("anthropic.test") { _, _ in
            (200, #"{"content":[{"type":"text","text":"{\"claims\":[]}"}],"stop_reason":"end_turn"}"#)
        }
        _ = try await RemoteClient.respond(Self.model(.anthropic, host: "anthropic.test", model: "claude-opus-5-5"),
                                           instructions: "rules", prompt: "facts", schemaName: "reading", schema: Self.schema)
        _ = try await RemoteClient.respond(Self.model(.anthropic, host: "anthropic.test", model: "claude-haiku-5-5"),
                                           instructions: "rules", prompt: "facts", schemaName: "reading", schema: Self.schema)
        let requests = Stub.requests("anthropic.test")
        let (opus, opusBody) = try #require(requests.first)
        #expect(opus.url?.path == "/v1/messages")
        #expect(opus.value(forHTTPHeaderField: "x-api-key") == "sk-test")
        #expect(opus.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(opus.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        let sent = json(opusBody)
        #expect(sent["system"] as? String == "rules")
        #expect(sent["fallbacks"] as? String == "default")
        let format = (sent["output_config"] as? [String: Any])?["format"] as? [String: Any]
        #expect(format?["type"] as? String == "json_schema")
        let haiku = try #require(requests.last)
        #expect(haiku.0.value(forHTTPHeaderField: "anthropic-beta") == nil && json(haiku.1)["fallbacks"] == nil,
                "Haiku takes no server-side fallback")
    }

    @Test func errorsMeanSomething() async throws {
        Stub.on("errors.test") { request, _ in
            switch request.value(forHTTPHeaderField: "Authorization") {
            case "Bearer bad": (401, #"{"error":{"message":"Incorrect API key"}}"#)
            case "Bearer busy": (429, "{}")
            default: (404, #"{"error":{"message":"The model `nope` does not exist"}}"#)
            }
        }
        await #expect(throws: RemoteError.unauthorized) {
            try await RemoteClient.respond(Self.model(.openAI, host: "errors.test", key: "bad"), instructions: "", prompt: "", schemaName: "r", schema: Self.schema)
        }
        await #expect(throws: RemoteError.rateLimited) {
            try await RemoteClient.respond(Self.model(.openAI, host: "errors.test", key: "busy"), instructions: "", prompt: "", schemaName: "r", schema: Self.schema)
        }
        await #expect(throws: RemoteError.http(status: 404, message: "The model `nope` does not exist")) {
            try await RemoteClient.respond(Self.model(.openAI, host: "errors.test", key: "x"), instructions: "", prompt: "", schemaName: "r", schema: Self.schema)
        }
    }

    @Test func anthropicRefusalsAreReported() async throws {
        Stub.on("refuse.test") { _, _ in (200, #"{"content":[],"stop_reason":"refusal"}"#) }
        await #expect(throws: RemoteError.refused) {
            try await RemoteClient.respond(Self.model(.anthropic, host: "refuse.test"), instructions: "", prompt: "", schemaName: "r", schema: Self.schema)
        }
    }

    @Test func modelsAreListedForBothStyles() async throws {
        Stub.on("list.test") { _, _ in (200, #"{"data":[{"id":"b-model"},{"id":"a-model"}]}"#) }
        #expect(try await RemoteClient.models(Self.model(.openRouter, host: "list.test")) == ["a-model", "b-model"])
        Stub.on("pages.test") { request, _ in
            request.url?.query()?.contains("after_id=m2") == true
                ? (200, #"{"data":[{"id":"m3"}],"has_more":false}"#)
                : (200, #"{"data":[{"id":"m1"},{"id":"m2"}],"has_more":true,"last_id":"m2"}"#)
        }
        #expect(try await RemoteClient.models(Self.model(.anthropic, host: "pages.test")) == ["m1", "m2", "m3"])
    }

    /// A provider's answer goes through the same check as Apple Intelligence's.
    @Test func providerReadingsAreGrounded() async throws {
        Stub.on("reading.test") { _, _ in
            let reply = #"{"summary":[{"sources":["F1"],"kind":"fact","text":"Written by Jane Roe."},{"sources":["F1"],"kind":"fact","text":"Written by John Smith."}],"cautions":[]}"#
            let body = try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": reply]]]])
            return (200, String(decoding: body, as: UTF8.self))
        }
        let sections = [FieldSection(title: "XMP", fields: [Field(id: FieldID(group: "XMP", name: "Creator"), value: "Jane Roe", isEditable: true, isDeletable: true)])]
        // Names reach a provider only when the person includes them.
        let remote = RemoteModel(provider: .openAI, baseURL: URL(string: "https://reading.test/v1")!, apiKey: "sk-test", model: "test-model",
                                 sharing: RemoteSharing(includesPeople: true), session: Stub.session)
        var last = Overview()
        for try await partial in Explainer.overview(fileName: "a.jpg", sections: sections, engine: .remote(remote),
                                                    locale: Locale(identifier: "en"), namer: \.label) {
            last = partial
        }
        #expect(last.summary.claims.map(\.text) == ["Written by Jane Roe."])
        #expect(last.summary.dropped == 1, "a name the facts don't hold is left out")
    }
}
