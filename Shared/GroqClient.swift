import Foundation

enum GroqError: LocalizedError, Equatable {
    case missingAPIKey
    case http(status: Int)
    case rateLimited(model: String, retryAfter: TimeInterval)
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
        case .rateLimited(let model, _): return "Groq rate limit reached for \(model). Wait a moment and retry."
        case .invalidResponse: return "Groq returned a response FreeFlow could not read."
        case .emptyOutput: return "Groq returned no text."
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
    static let transcription = "whisper-large-v3"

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
    func transcribe(fileURL: URL, language: String? = "en") async throws -> String {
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
                ("model", GroqModel.transcription),
                ("response_format", "verbose_json"),
                ("temperature", "0"),
            ] + (language.map { [("language", $0)] } ?? []),
            audioURL: compressed ?? fileURL
        )

        let data = try await send(request, bodyFile: bodyURL, model: GroqModel.transcription)
        do {
            return try TranscriptionResponseParser.parse(data)
        } catch {
            throw GroqError.invalidResponse
        }
    }

    /// One chat completion at temperature 0; returns the message content.
    func chat(model: GroqModel, system: String, user: String) async throws -> String {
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
        if let maxTokens = model.maxCompletionTokens { payload["max_completion_tokens"] = maxTokens }
        if let effort = model.reasoningEffort { payload["reasoning_effort"] = effort }
        if let include = model.includeReasoning { payload["include_reasoning"] = include }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await send(request, bodyFile: nil, model: model.id)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              var content = message["content"] as? String else {
            throw GroqError.invalidResponse
        }
        if model.stripsThinkTags { content = GroqModel.stripThinkTags(content) }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GroqError.emptyOutput
        }
        return content
    }

    // MARK: Plumbing

    private func send(_ request: URLRequest, bodyFile: URL?, model: String) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request, bodyFile)
        } catch let error as URLError {
            switch error.code {
            case .timedOut: throw GroqError.timedOut
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .cannotFindHost, .cannotConnectToHost:
                throw GroqError.offline
            case .cancelled: throw CancellationError()
            default: throw GroqError.network(error.localizedDescription)
            }
        }
        guard let http = response as? HTTPURLResponse else { throw GroqError.invalidResponse }
        switch http.statusCode {
        case 200: return data
        case 429: throw GroqError.rateLimited(model: model, retryAfter: ModelCooldowns.retryAfter(from: http))
        default: throw GroqError.http(status: http.statusCode)
        }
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
