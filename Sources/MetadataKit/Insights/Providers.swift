import Foundation

/// A service that can read metadata in place of Apple Intelligence, with the user's own API key.
public struct AIProvider: Identifiable, Hashable, Sendable {
    /// The two request formats every supported service speaks.
    public enum Style: String, Sendable {
        /// OpenAI chat completions, which OpenAI, Gemini, OpenRouter, Kimi, Z.ai and local servers accept.
        case openAI
        /// Anthropic's Messages API.
        case anthropic
    }

    /// A known address for the service, such as its China or international endpoint.
    public struct Endpoint: Hashable, Sendable {
        public let label: String
        public let url: URL

        fileprivate init?(label: String, address: String) {
            guard let url = URL(string: address) else { return nil }
            self.label = label
            self.url = url
        }
    }

    public let id: String
    public let name: String
    public let style: Style
    /// Known addresses, the usual one first. A custom provider has none: its address is typed in.
    public let endpoints: [Endpoint]
    public let needsKey: Bool
    /// Where people get a key.
    public let keyPage: URL?
    /// The model to use before the list of models is loaded, when there is a sensible one.
    public let defaultModel: String?

    public static let openAI = AIProvider(
        id: "openai", name: "OpenAI", style: .openAI,
        endpoints: [Endpoint(label: "OpenAI", address: "https://api.openai.com/v1")].compactMap { $0 },
        needsKey: true, keyPage: URL(string: "https://platform.openai.com/api-keys"), defaultModel: nil)
    public static let anthropic = AIProvider(
        id: "anthropic", name: "Anthropic", style: .anthropic,
        endpoints: [Endpoint(label: "Anthropic", address: "https://api.anthropic.com/v1")].compactMap { $0 },
        needsKey: true, keyPage: URL(string: "https://platform.claude.com/settings/keys"), defaultModel: "claude-opus-5-5")
    public static let gemini = AIProvider(
        id: "gemini", name: "Google Gemini", style: .openAI,
        endpoints: [Endpoint(label: "Google AI Studio", address: "https://generativelanguage.googleapis.com/v1beta/openai")].compactMap { $0 },
        needsKey: true, keyPage: URL(string: "https://aistudio.google.com/apikey"), defaultModel: nil)
    public static let openRouter = AIProvider(
        id: "openrouter", name: "OpenRouter", style: .openAI,
        endpoints: [Endpoint(label: "OpenRouter", address: "https://openrouter.ai/api/v1")].compactMap { $0 },
        needsKey: true, keyPage: URL(string: "https://openrouter.ai/keys"), defaultModel: nil)
    public static let kimi = AIProvider(
        id: "kimi", name: "Kimi", style: .openAI,
        endpoints: [Endpoint(label: "moonshot.cn", address: "https://api.moonshot.cn/v1"),
                    Endpoint(label: "moonshot.ai", address: "https://api.moonshot.ai/v1")].compactMap { $0 },
        needsKey: true, keyPage: URL(string: "https://platform.moonshot.cn/console/api-keys"), defaultModel: nil)
    public static let zai = AIProvider(
        id: "zai", name: "Z.ai GLM", style: .openAI,
        endpoints: [Endpoint(label: "bigmodel.cn", address: "https://open.bigmodel.cn/api/paas/v4"),
                    Endpoint(label: "z.ai", address: "https://api.z.ai/api/paas/v4")].compactMap { $0 },
        needsKey: true, keyPage: URL(string: "https://open.bigmodel.cn/usercenter/apikeys"), defaultModel: nil)
    /// Any server that speaks OpenAI chat completions: Ollama, LM Studio, a company gateway…
    public static let custom = AIProvider(
        id: "custom", name: "Custom", style: .openAI,
        endpoints: [Endpoint(label: "Ollama", address: "http://localhost:11434/v1"),
                    Endpoint(label: "LM Studio", address: "http://localhost:1234/v1")].compactMap { $0 },
        needsKey: false, keyPage: nil, defaultModel: nil)

    public static let all: [AIProvider] = [openAI, anthropic, gemini, openRouter, kimi, zai, custom]

    public static func named(_ id: String) -> AIProvider? { all.first { $0.id == id } }
}

/// A configured provider: where to send requests, with which key and model.
public struct RemoteModel: Sendable {
    public let provider: AIProvider
    public let baseURL: URL
    public let apiKey: String
    public let model: String
    /// The calling app's name, which OpenRouter shows in its usage records.
    public let appName: String?
    public let sharing: RemoteSharing
    let session: URLSession

    public static func permits(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return false }
        return parts.scheme?.lowercased() == "https"
            || (parts.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host))
    }

    public init(provider: AIProvider, baseURL: URL, apiKey: String, model: String, appName: String? = nil, sharing: RemoteSharing = .standard,
                session: URLSession = .shared) {
        self.provider = provider
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.appName = appName
        self.sharing = sharing
        self.session = session
    }
}

/// Why a provider request failed, in terms the interface can act on.
public enum RemoteError: Error, Equatable, Sendable {
    /// The key was missing, wrong or lacks access.
    case unauthorized
    case rateLimited
    case contextTooLong
    /// The model declined to answer.
    case refused
    /// The answer could not be read as the JSON asked for.
    case invalidResponse
    /// Any other HTTP error, with the service's own message.
    case http(status: Int, message: String)
}

/// A JSON value, for request bodies and schemas.
indirect enum JSONValue: Encodable, Sendable, Equatable {
    case string(String)
    case number(Int)
    case bool(Bool)
    case array([JSONValue])
    case object([(String, JSONValue)])

    static func == (a: JSONValue, b: JSONValue) -> Bool {
        (try? JSONEncoder().encode(a)) == (try? JSONEncoder().encode(b))
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .string(let s): var c = encoder.singleValueContainer(); try c.encode(s)
        case .number(let n): var c = encoder.singleValueContainer(); try c.encode(n)
        case .bool(let b): var c = encoder.singleValueContainer(); try c.encode(b)
        case .array(let items): var c = encoder.unkeyedContainer(); for item in items { try c.encode(item) }
        case .object(let pairs):
            var c = encoder.container(keyedBy: Key.self)
            for (key, value) in pairs { try c.encode(value, forKey: Key(key)) }
        }
    }

    private struct Key: CodingKey {
        let stringValue: String
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }

    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// Sends one request to a provider and returns the JSON object it answered with.
enum RemoteClient {
    /// Anthropic models that accept the server-side refusal fallback.
    private static let fallbackModels: Set<String> = ["claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"]
    private static let anthropicVersion = "2026-10-21"
    private static let fallbackBeta = "server-side-fallback-2026-07-01"
    private static let anthropicMaxTokens = 16000
    private static let timeout: TimeInterval = 120

    static func respond(_ model: RemoteModel, instructions: String, prompt: String, schemaName: String, schema: JSONValue) async throws -> Data {
        guard RemoteModel.permits(model.baseURL) else { throw RemoteError.invalidResponse }
        return switch model.provider.style {
        case .anthropic: try await anthropic(model, instructions: instructions, prompt: prompt, schema: schema)
        case .openAI: try await openAI(model, instructions: instructions, prompt: prompt, schemaName: schemaName, schema: schema)
        }
    }

    /// The names of the models the key can use.
    static func models(_ model: RemoteModel) async throws -> [String] {
        guard RemoteModel.permits(model.baseURL) else { throw RemoteError.invalidResponse }
        switch model.provider.style {
        case .openAI:
            let data = try await send(get(model, "models"), model)
            guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else { throw RemoteError.invalidResponse }
            return list.data.map(\.id).sorted()
        case .anthropic:
            var ids: [String] = []
            var after: String?
            var seen: Set<String> = []
            repeat {
                var query = [URLQueryItem(name: "limit", value: "100")]
                if let after {
                    guard seen.count < 100, seen.insert(after).inserted else { throw RemoteError.invalidResponse }
                    query.append(URLQueryItem(name: "after_id", value: after))
                }
                let data = try await send(get(model, "models", query: query), model)
                guard let page = try? JSONDecoder().decode(ModelList.self, from: data) else { throw RemoteError.invalidResponse }
                ids += page.data.map(\.id)
                after = page.has_more == true ? page.last_id : nil
            } while after != nil
            return ids
        }
    }

    // MARK: OpenAI chat completions

    private enum Format { case schema, object, none }

    private static func openAI(_ model: RemoteModel, instructions: String, prompt: String, schemaName: String, schema: JSONValue) async throws -> Data {
        // Strict JSON schemas are the most reliable; not every service or local server takes them, so this steps
        // down to a plain JSON object, then to the schema in the instructions alone.
        var format = Format.schema
        while true {
            var body: [(String, JSONValue)] = [
                ("model", .string(model.model)),
                ("messages", .array([
                    .object([("role", .string("system")), ("content", .string(instructions + schemaHint(schema)))]),
                    .object([("role", .string("user")), ("content", .string(prompt))]),
                ])),
            ]
            switch format {
            case .schema:
                body.append(("response_format", .object([
                    ("type", .string("json_schema")),
                    ("json_schema", .object([("name", .string(schemaName)), ("strict", .bool(true)), ("schema", schema)])),
                ])))
            case .object:
                body.append(("response_format", .object([("type", .string("json_object"))])))
            case .none:
                break
            }
            do {
                let data = try await send(post(model, "chat/completions", body: .object(body)), model)
                guard let reply = try? JSONDecoder().decode(ChatReply.self, from: data), let choice = reply.choices.first else {
                    throw RemoteError.invalidResponse
                }
                if choice.finish_reason == "content_filter" { throw RemoteError.refused }
                guard let content = choice.message.content, let json = jsonObject(in: content) else { throw RemoteError.invalidResponse }
                return json
            } catch RemoteError.http(let status, let message) where status == 400 || status == 422 {
                let aboutFormat = ["response_format", "json_schema", "json_object", "structured"].contains { message.lowercased().contains($0) }
                guard aboutFormat, format != .none else { throw RemoteError.http(status: status, message: message) }
                format = format == .schema ? .object : .none
            }
        }
    }

    private static func schemaHint(_ schema: JSONValue) -> String {
        "\n\nReply with one JSON object and nothing else. It must match this JSON schema:\n" + schema.text
    }

    /// The JSON object in a reply, without the code fences or words some models put around it.
    static func jsonObject(in text: String) -> Data? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        let data = Data(text[start...end].utf8)
        return (try? JSONSerialization.jsonObject(with: data)) is [String: Any] ? data : nil
    }

    // MARK: Anthropic Messages

    private static func anthropic(_ model: RemoteModel, instructions: String, prompt: String, schema: JSONValue) async throws -> Data {
        var body: [(String, JSONValue)] = [
            ("model", .string(model.model)),
            ("max_tokens", .number(anthropicMaxTokens)),
            ("system", .string(instructions)),
            ("messages", .array([.object([("role", .string("user")), ("content", .string(prompt))])])),
            ("output_config", .object([("format", .object([("type", .string("json_schema")), ("schema", schema)]))])),
        ]
        let fallback = fallbackModels.contains(model.model)
        if fallback { body.append(("fallbacks", .string("default"))) }
        var request = post(model, "messages", body: .object(body))
        if fallback { request.setValue(fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        let data = try await send(request, model)
        guard let reply = try? JSONDecoder().decode(MessageReply.self, from: data) else { throw RemoteError.invalidResponse }
        if reply.stop_reason == "refusal" { throw RemoteError.refused }
        if reply.stop_reason == "max_tokens" { throw RemoteError.invalidResponse }
        let text = reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        guard let json = jsonObject(in: text) else { throw RemoteError.invalidResponse }
        return json
    }

    // MARK: HTTP

    private static func get(_ model: RemoteModel, _ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var url = model.baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        authorize(&request, model)
        return request
    }

    private static func post(_ model: RemoteModel, _ path: String, body: JSONValue) -> URLRequest {
        var request = URLRequest(url: model.baseURL.appending(path: path), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(body)
        authorize(&request, model)
        return request
    }

    private static func authorize(_ request: inout URLRequest, _ model: RemoteModel) {
        switch model.provider.style {
        case .anthropic:
            request.setValue(model.apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        case .openAI:
            if !model.apiKey.isEmpty { request.setValue("Bearer \(model.apiKey)", forHTTPHeaderField: "Authorization") }
            if model.provider.id == AIProvider.openRouter.id, let appName = model.appName {
                request.setValue(appName, forHTTPHeaderField: "X-Title")
            }
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func send(_ request: URLRequest, _ model: RemoteModel) async throws -> Data {
        let (data, response) = try await model.session.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw RemoteError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw RemoteError.unauthorized
        case 429: throw RemoteError.rateLimited
        case 413: throw RemoteError.contextTooLong
        default:
            let message = errorMessage(data)
            if ["context length", "context window", "too long", "maximum context", "too many tokens"].contains(where: message.lowercased().contains) {
                throw RemoteError.contextTooLong
            }
            throw RemoteError.http(status: http.statusCode, message: message)
        }
    }

    /// The message in either service's error body, or the body itself.
    private static func errorMessage(_ data: Data) -> String {
        if let body = try? JSONDecoder().decode(ErrorBody.self, from: data), let message = body.error?.message ?? body.message {
            return message
        }
        return String(decoding: data.prefix(300), as: UTF8.self)
    }

    private struct ModelList: Decodable {
        struct Item: Decodable { let id: String }
        let data: [Item]
        let has_more: Bool?
        let last_id: String?
    }

    private struct ChatReply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
            let finish_reason: String?
        }
        let choices: [Choice]
    }

    private struct MessageReply: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        let content: [Block]
        let stop_reason: String?
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable { let message: String? }
        let error: Detail?
        let message: String?
    }
}
