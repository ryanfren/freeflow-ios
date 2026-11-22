import Foundation

enum GroqError: LocalizedError, Equatable {
    case missingAPIKey
    case http(status: Int)
    /// `limit` names which limit was hit ("tokens per minute"), when Groq says.
    case rateLimited(model: String, retryAfter: TimeInterval, limit: String?)
    case modelUnavailable(model: String)
    case invalidResponse
    case emptyOutput
    case timedOut
    case offline
    case network(String)
    case audioMissing

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "No Groq API key. Add one in the FreeFlow app."
        case .http(let status):
            switch status {
            case 401: return "Groq rejected the API key. Check it in the FreeFlow app."
            case 403: return "The API key lacks permission for this request (HTTP 403)."
            case 413: return "The recording is too large for Groq (HTTP 413)."
            case 500..<600: return "Groq had a server error (HTTP \(status)). Try again in a moment."
            default: return "Groq rejected the request (HTTP \(status))."
            }
        case .rateLimited(let model, _, let limit):
            return "Groq rate limit reached\(limit.map { " (\($0))" } ?? "") for \(model)."
        case .modelUnavailable(let model): return "Groq no longer offers \(model)."
        case .invalidResponse: return "Groq returned a response FreeFlow could not read."
        case .emptyOutput: return "The cleanup model returned an empty answer."
        case .timedOut: return "The request to Groq timed out."
        case .offline: return "No internet connection."
        case .network(let message): return "Network error: \(message)"
        case .audioMissing: return "The saved audio for this dictation is gone."
        }
    }
}

/// Per-model request options, from FreeFlow's ModelConfiguration.
struct GroqModel: Equatable {
    let id: String
    var maxCompletionTokens: Int?
    var reasoningEffort: String?
    var includeReasoning: Bool?
    var stripsThinkTags = false

    static let cleanupPrimary = GroqModel(id: "openai/gpt-oss-20b", maxCompletionTokens: 4096, reasoningEffort: "low", includeReasoning: false)
    static let cleanupFallback = GroqModel(id: "qwen/qwen3.8-27b", reasoningEffort: "none", includeReasoning: false, stripsThinkTags: true)
    static let cleanupLastResort = GroqModel(id: "openai/gpt-oss-120b", reasoningEffort: "low", includeReasoning: false)
    /// Tried in order. Each has its own rate limits on Groq, so a limit on one leaves the others usable.
    static let cleanupChain = [cleanupPrimary, cleanupFallback, cleanupLastResort]
    static let transcription = "whisper-large-v3"
    /// Faster and slightly less accurate; has its own rate limits.
    static let transcriptionFallback = "whisper-large-v3-turbo"
    static let transcriptionChain = [transcription, transcriptionFallback]

    /// Removes leading `<think>…</think>` blocks, including one cut off before closing.
    static func stripThinkTags(_ text: String) -> String {
        var cleaned = text
        for pattern in [#"^(?:\s*<think>[\s\S]*?</think>)+"#, #"^\s*<think>[\s\S]*$"#] {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Talks to Groq's OpenAI-compatible API directly; there is no FreeFlow server.
struct GroqClient {
    typealias Transport = @Sendable (URLRequest, URL?) async throws -> (Data, URLResponse)

    static let baseURL = URL(string: "https://api.groq.com/openai/v1")!
    static let transcriptionTimeout: TimeInterval = 45
    static let chatTimeout: TimeInterval = 20

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    var apiKey: String
    /// Receives one line per request: endpoint, model, status and Groq's rate-limit
    /// figures. Never any dictated text.
    var log: (@Sendable (String) -> Void)?
    /// Sends a request; a non-nil file URL is uploaded as the body.
    var transport: Transport = { request, bodyFile in
        if let bodyFile {
            return try await GroqClient.session.upload(for: request, fromFile: bodyFile)
        }
        return try await GroqClient.session.data(for: request)
    }

    init(apiKey: String = KeychainStore.loadAPIKey()) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(apiKey: String, transport: @escaping Transport) {
        self.apiKey = apiKey
        self.transport = transport
    }

    // MARK: Requests

    func validateKey() async -> Bool {
        guard !apiKey.isEmpty else { return false }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("models"))
        request.timeoutInterval = 10
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        guard let (_, response) = try? await transport(request, nil) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Transcribes a WAV file and returns the text ("" when Whisper heard no speech).
    /// - Parameter language: a Whisper language code, or nil to let Whisper detect it.
    func transcribe(fileURL: URL, language: String? = "en", model: String = GroqModel.transcription) async throws -> String {
        guard !apiKey.isEmpty else { throw GroqError.missingAPIKey }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { throw GroqError.audioMissing }

        let boundary = "freeflow-\(UUID().uuidString)"
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("audio/transcriptions"))
        request.httpMethod = "POST"
        request.timeoutInterval = Self.transcriptionTimeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        // Upload a compressed copy when that is worthwhile; the WAV on disk stays the original.
        let compressed = AudioCompressor.compressedCopy(of: fileURL)
        defer { if let compressed { try? FileManager.default.removeItem(at: compressed) } }

        // The body goes through a temporary file so a long recording is never held in
        // memory twice; the keyboard extension has a small memory budget.
        let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(boundary).body")
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        try Self.writeMultipartBody(
            to: bodyURL,
            boundary: boundary,
            fields: [
                ("model", model),
                ("response_format", "verbose_json"),
                ("temperature", "0"),
            ] + (language.map { [("language", $0)] } ?? []),
            audioURL: compressed ?? fileURL
        )

        let (data, _) = try await send(request, bodyFile: bodyURL, model: model, label: "transcribe")
        do {
            return try TranscriptionResponseParser.parse(data)
        } catch {
            throw GroqError.invalidResponse
        }
    }

    /// One chat completion at temperature 0; returns the message content.
    /// - Parameter maxCompletionTokens: overrides the model's default output budget.
    func chat(model: GroqModel, system: String, user: String, maxCompletionTokens: Int? = nil) async throws -> String {
        guard !apiKey.isEmpty else { throw GroqError.missingAPIKey }
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = Self.chatTimeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "model": model.id,
            "temperature": 0.0,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        if let maxTokens = maxCompletionTokens ?? model.maxCompletionTokens { payload["max_completion_tokens"] = maxTokens }
        if let effort = model.reasoningEffort { payload["reasoning_effort"] = effort }
        if let include = model.includeReasoning { payload["include_reasoning"] = include }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await send(request, bodyFile: nil, model: model.id, label: "chat")
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw GroqError.invalidResponse
        }
        // A model can spend its whole budget reasoning and leave the answer empty or null.
        var content = message["content"] as? String ?? ""
        if model.stripsThinkTags { content = GroqModel.stripThinkTags(content) }
        let isEmpty = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let usage = json["usage"] as? [String: Any] {
            let finish = choices.first?["finish_reason"] as? String ?? "?"
            let prompt = (usage["prompt_tokens"] as? NSNumber)?.intValue ?? 0
            let completion = (usage["completion_tokens"] as? NSNumber)?.intValue ?? 0
            log?("  \(model.id): finish=\(finish), tokens \(prompt) in / \(completion) out\(isEmpty ? ", EMPTY ANSWER" : "")")
        }
        _ = response
        guard !isEmpty else { throw GroqError.emptyOutput }
        return content
    }

    // MARK: Plumbing

    private func send(_ request: URLRequest, bodyFile: URL?, model: String, label: String) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        let started = Date()
        do {
            (data, response) = try await transport(request, bodyFile)
        } catch let error as URLError {
            log?("\(label) \(model): \(error.code == .timedOut ? "timed out" : "network error \(error.code.rawValue)")")
            switch error.code {
            case .timedOut: throw GroqError.timedOut
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .cannotFindHost, .cannotConnectToHost:
                throw GroqError.offline
            case .cancelled: throw CancellationError()
            default: throw GroqError.network(error.localizedDescription)
            }
        }
        guard let http = response as? HTTPURLResponse else { throw GroqError.invalidResponse }
        let serverMessage = http.statusCode == 200 ? nil : Self.serverMessage(from: data)
        log?(Self.logLine(label: label, model: model, response: http, seconds: Date().timeIntervalSince(started), serverMessage: serverMessage))
        switch http.statusCode {
        case 200:
            return (data, http)
        case 429:
            let details = Self.rateLimitDetails(from: serverMessage)
            throw GroqError.rateLimited(
                model: model,
                retryAfter: ModelCooldowns.retryAfter(from: http, bodyHint: details.retryAfter),
                limit: details.limit
            )
        case 404:
            throw GroqError.modelUnavailable(model: model)
        case 400 where serverMessage?.contains("decommissioned") == true || serverMessage?.contains("does not exist") == true:
            throw GroqError.modelUnavailable(model: model)
        default:
            throw GroqError.http(status: http.statusCode)
        }
    }

    /// Groq's error text, with the account's organisation ID removed.
    static func serverMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let message = error["message"] as? String else { return nil }
        return message.replacingOccurrences(of: #"org_[A-Za-z0-9]+"#, with: "org_…", options: .regularExpression)
    }

    /// Pulls the limit's name and wait time out of a message such as "Rate limit reached
    /// for model `x` … on tokens per minute (TPM): Limit 8000, Used 7900, Requested 1500.
    /// Please try again in 10.5s."
    static func rateLimitDetails(from message: String?) -> (limit: String?, retryAfter: TimeInterval?) {
        guard let message else { return (nil, nil) }
        func capture(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
                  let range = Range(match.range(at: 1), in: message) else { return nil }
            return String(message[range])
        }
        let limit = capture(#"\bon ([a-z ]+?) \([A-Z]+\)"#)
        let retryAfter = capture(#"try again in ([0-9hms.]+?)\.?(?:\s|$)"#).flatMap(ModelCooldowns.parseDuration)
        return (limit, retryAfter)
    }

    static func logLine(label: String, model: String, response: HTTPURLResponse, seconds: TimeInterval, serverMessage: String?) -> String {
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }
        var parts = ["\(label) \(model): HTTP \(response.statusCode) in \(String(format: "%.1f", seconds))s"]
        if let tokens = header("x-ratelimit-remaining-tokens"), let limit = header("x-ratelimit-limit-tokens") {
            parts.append("tokens/min left \(tokens)/\(limit)")
        }
        if let requests = header("x-ratelimit-remaining-requests"), let limit = header("x-ratelimit-limit-requests") {
            parts.append("requests/day left \(requests)/\(limit)")
        }
        if let retry = header("retry-after") { parts.append("retry-after \(retry)s") }
        if let serverMessage { parts.append("Groq said: \(serverMessage)") }
        return parts.joined(separator: "; ")
    }

    static func writeMultipartBody(to url: URL, boundary: String, fields: [(String, String)], audioURL: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }

        var head = ""
        for (name, value) in fields {
            head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        let isM4A = audioURL.pathExtension.lowercased() == "m4a"
        let fileName = isM4A ? "audio.m4a" : "audio.wav"
        let contentType = isM4A ? "audio/mp4" : "audio/wav"
        head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\nContent-Type: \(contentType)\r\n\r\n"
        try output.write(contentsOf: Data(head.utf8))

        let input = try FileHandle(forReadingFrom: audioURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }
}
