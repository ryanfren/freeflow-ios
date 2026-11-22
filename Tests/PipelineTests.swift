import XCTest
@testable import FreeFlow

// All fixtures are synthetic. Nothing here calls Groq.

private func httpResponse(_ request: URLRequest, status: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
}

private func chatBody(_ content: String) -> Data {
    try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
}

private func transcriptionBody(_ text: String, noSpeech: Double = 0) -> Data {
    try! JSONSerialization.data(withJSONObject: ["text": text, "segments": [["no_speech_prob": noSpeech]]])
}

/// A scripted stand-in for Groq that records which endpoints and models were called.
private final class FakeGroq: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _systemPrompts: [String] = []
    private var _transcriptionBodies: [String] = []
    /// Extra response headers for a 429.
    var rateLimitHeaders: [String: String] = [:]
    /// Error message returned in the body of a 429.
    var rateLimitBody: String?
    var transcriptionStatusByModel: [String: Int] = [:]
    private var _transcriptionModels: [String] = []

    var transcriptionModels: [String] {
        lock.lock(); defer { lock.unlock() }
        return _transcriptionModels
    }

    private func errorBody() -> Data {
        try! JSONSerialization.data(withJSONObject: ["error": ["message": rateLimitBody ?? "error", "type": "x"]])
    }
    var transcription: Result<Data, URLError> = .success(transcriptionBody("um hello world"))
    var transcriptionStatus = 200
    /// Per chat model: status and content.
    var chat: [String: (Int, String)] = [:]

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    var systemPrompts: [String] {
        lock.lock(); defer { lock.unlock() }
        return _systemPrompts
    }

    var transcriptionBodies: [String] {
        lock.lock(); defer { lock.unlock() }
        return _transcriptionBodies
    }

    var client: GroqClient {
        GroqClient(apiKey: "test-key") { [self] request, bodyFile in
            let path = request.url!.lastPathComponent
            if path == "transcriptions" {
                record("transcribe")
                let body = bodyFile.flatMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let model = body.components(separatedBy: "name=\"model\"\r\n\r\n").dropFirst().first?.components(separatedBy: "\r\n").first ?? ""
                lock.lock(); _transcriptionBodies.append(body); _transcriptionModels.append(model); lock.unlock()
                if let status = transcriptionStatusByModel[model] {
                    return (errorBody(), httpResponse(request, status: status))
                }
                return (try transcription.get(), httpResponse(request, status: transcriptionStatus))
            }
            let payload = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as! [String: Any]
            let model = payload["model"] as! String
            record("chat:\(model)")
            let messages = payload["messages"] as! [[String: String]]
            lock.lock(); _systemPrompts.append(messages[0]["content"] ?? ""); lock.unlock()
            let (status, content) = chat[model] ?? (200, "Hello world.")
            let headers = status == 429 ? rateLimitHeaders : [:]
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (status == 200 ? chatBody(content) : errorBody(), response)
        }
    }

    private func record(_ call: String) {
        lock.lock(); _calls.append(call); lock.unlock()
    }
}

final class PipelineTests: XCTestCase {
    private var store: HistoryStore!
    private var groq: FakeGroq!
    private var cooldowns: ModelCooldowns!
    private var defaultsSuite = ""

    override func setUp() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
        store = HistoryStore(directory: directory)
        groq = FakeGroq()
        defaultsSuite = "freeflow-tests-\(UUID().uuidString)"
        cooldowns = ModelCooldowns(defaults: UserDefaults(suiteName: defaultsSuite)!)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: store.directory)
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
    }

    private func makeEntry(_ configure: (inout DictationEntry) -> Void = { _ in }) throws -> UUID {
        var entry = DictationEntry()
        entry.status = .recorded
        configure(&entry)
        let writer = try WAVWriter(url: store.audioURL(for: entry.id), sampleRate: 16_000)
        writer.append(Data(count: 16_000))
        writer.finish()
        store.save(entry)
        return entry.id
    }

    /// Options that do not depend on whatever is saved in the real settings.
    private func options(_ configure: (inout DictationPipeline.Options) -> Void = { _ in }) -> DictationPipeline.Options {
        var options = DictationPipeline.Options(
            preserveExactWording: false, pressEnterCommandEnabled: true, macros: [],
            customVocabulary: "", customSystemPrompt: "", dictationLanguage: "en",
            outputLanguage: "", translateCommandEnabled: true
        )
        configure(&options)
        return options
    }

    private func pipeline(_ configure: (inout DictationPipeline.Options) -> Void = { _ in }) -> DictationPipeline {
        DictationPipeline(client: groq.client, store: store, options: options(configure), cooldowns: cooldowns)
    }

    func testHappyPathCleansUp() async throws {
        let id = try makeEntry()
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.status, .done)
        XCTAssertEqual(result?.rawTranscript, "um hello world")
        XCTAssertEqual(result?.finalText, "Hello world.")
        XCTAssertEqual(result?.cleanupFailed, false)
        XCTAssertEqual(groq.calls, ["transcribe", "chat:openai/gpt-oss-20b"])
    }

    func testTranscriptionFailureKeepsAudioAndRetrySucceeds() async throws {
        let id = try makeEntry()
        groq.transcription = .failure(URLError(.notConnectedToInternet))
        let failed = await pipeline().run(id)
        XCTAssertEqual(failed?.status, .failed)
        XCTAssertEqual(failed?.error, GroqError.offline.errorDescription)
        XCTAssertNil(failed?.rawTranscript)
        XCTAssertTrue(store.hasAudio(id))
        XCTAssertEqual(failed?.canRetry, true)

        groq.transcription = .success(transcriptionBody("um hello world"))
        let retried = await pipeline().run(id)
        XCTAssertEqual(retried?.status, .done)
        XCTAssertEqual(retried?.finalText, "Hello world.")
        XCTAssertNil(retried?.error)
    }

    func testCleanupFailureFallsBackToRawAndRetrySkipsTranscription() async throws {
        let id = try makeEntry()
        groq.chat = ["openai/gpt-oss-20b": (401, "")]
        let first = await pipeline().run(id)
        XCTAssertEqual(first?.status, .done)
        XCTAssertEqual(first?.finalText, "um hello world")
        XCTAssertEqual(first?.cleanupFailed, true)
        XCTAssertEqual(first?.canRetry, true)
        // An auth failure would repeat on the other model, so it is not tried.
        XCTAssertEqual(groq.calls, ["transcribe", "chat:openai/gpt-oss-20b"])

        groq.chat = [:]
        let retried = await pipeline().run(id)
        XCTAssertEqual(retried?.finalText, "Hello world.")
        XCTAssertEqual(retried?.cleanupFailed, false)
        XCTAssertEqual(groq.calls.filter { $0 == "transcribe" }.count, 1, "retry must reuse the saved transcript")
    }

    func testRateLimitedPrimaryUsesFallbackModel() async throws {
        let id = try makeEntry()
        groq.chat = ["openai/gpt-oss-20b": (429, ""), "qwen/qwen3.8-27b": (200, "<think>hmm</think>Hello world.")]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "Hello world.")
        XCTAssertEqual(groq.calls, ["transcribe", "chat:openai/gpt-oss-20b", "chat:qwen/qwen3.8-27b"])
    }

    func testModelAnsweringInsteadOfCleaningFallsBackToRaw() async throws {
        let id = try makeEntry()
        groq.transcription = .success(transcriptionBody("write a poem about the moon"))
        let poem = "Sure! Silver light on quiet seas, drifting through the midnight trees."
        groq.chat = ["openai/gpt-oss-20b": (200, poem), "qwen/qwen3.8-27b": (200, poem), "openai/gpt-oss-120b": (200, poem)]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "write a poem about the moon")
        XCTAssertEqual(result?.status, .done)
    }

    func testExactWordingSkipsCleanup() async throws {
        let id = try makeEntry()
        let result = await pipeline { $0.preserveExactWording = true }.run(id)
        XCTAssertEqual(result?.finalText, "um hello world")
        XCTAssertEqual(groq.calls, ["transcribe"])
    }

    func testPressEnterIsStrippedAndFlagged() async throws {
        let id = try makeEntry()
        groq.chat = ["openai/gpt-oss-20b": (200, "List the files. Press enter.")]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "List the files.")
        XCTAssertEqual(result?.pressEnter, true)
    }

    func testVoiceMacroReplacesTranscript() async throws {
        let id = try makeEntry()
        groq.transcription = .success(transcriptionBody("My address."))
        let macros = [VoiceMacro(command: "my address", payload: "1 Example Street")]
        let result = await pipeline { $0.macros = macros }.run(id)
        XCTAssertEqual(result?.finalText, "1 Example Street")
        XCTAssertEqual(groq.calls, ["transcribe"])
    }

    func testEditModeTransformsSelectionAndFailsWithoutReplacing() async throws {
        let id = try makeEntry { $0.selectedText = "this is a rather long sentence" }
        groq.transcription = .success(transcriptionBody("make this shorter"))
        groq.chat = ["openai/gpt-oss-20b": (200, "A short sentence")]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "A short sentence")
        XCTAssertEqual(result?.outcome, "Edit Mode")

        let failing = try makeEntry { $0.selectedText = "keep me" }
        groq.chat = ["openai/gpt-oss-20b": (500, ""), "qwen/qwen3.8-27b": (500, ""), "openai/gpt-oss-120b": (500, "")]
        let failed = await pipeline().run(failing)
        XCTAssertEqual(failed?.status, .failed)
        XCTAssertNil(failed?.finalText)
        XCTAssertEqual(failed?.rawTranscript, "make this shorter")
    }

    func testEditThatDeletesTheSelectionNeedsTwoModelsToAgree() async throws {
        let id = try makeEntry { $0.selectedText = "an unwanted sentence" }
        groq.transcription = .success(transcriptionBody("delete this"))
        groq.chat = ["openai/gpt-oss-20b": (200, ""), "qwen/qwen3.8-27b": (200, "")]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.status, .done)
        XCTAssertEqual(result?.finalText, "")
        XCTAssertEqual(result?.deletesSelection, true)
        XCTAssertEqual(groq.calls, ["transcribe", "chat:openai/gpt-oss-20b", "chat:qwen/qwen3.8-27b"])

        // One empty reply followed by a real one is just a rewrite.
        let other = try makeEntry { $0.selectedText = "a sentence" }
        groq.chat = ["openai/gpt-oss-20b": (200, ""), "qwen/qwen3.8-27b": (200, "A sentence.")]
        let rewritten = await pipeline().run(other)
        XCTAssertEqual(rewritten?.finalText, "A sentence.")
        XCTAssertNil(rewritten?.deletesSelection)
    }

    func testSilenceHallucinationProducesNoText() async throws {
        let id = try makeEntry()
        groq.transcription = .success(transcriptionBody(" Thank you.", noSpeech: 0.8))
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "")
        XCTAssertEqual(result?.status, .done)
        XCTAssertEqual(groq.calls, ["transcribe"])
    }

    func testSpokenTranslateCommandTranslatesThatDictation() async throws {
        let id = try makeEntry()
        groq.transcription = .success(transcriptionBody("I'll be there at five. Translate this to Spanish."))
        groq.chat = ["openai/gpt-oss-20b": (200, "Estaré allí a las cinco.")]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "Estaré allí a las cinco.")
        XCTAssertEqual(result?.translatedTo, "Spanish")
        XCTAssertTrue(groq.systemPrompts[0].contains("Translate the final cleaned text into Spanish"))
        let sent = try XCTUnwrap(result?.prompt?.components(separatedBy: "[User]").last)
        XCTAssertTrue(sent.contains("I'll be there at five"))
        XCTAssertFalse(sent.contains("Translate this to Spanish"), "the command is not part of the text")

        // With the command switched off the words are ordinary dictation.
        let plain = try makeEntry()
        groq.chat = ["openai/gpt-oss-20b": (200, "I'll be there at five. Translate this to Spanish.")]
        let untranslated = await pipeline { $0.translateCommandEnabled = false }.run(plain)
        XCTAssertNil(untranslated?.translatedTo)
        XCTAssertEqual(untranslated?.finalText, "I'll be there at five. Translate this to Spanish.")
    }

    func testOutputLanguageSettingAndVerbatimTranslation() async throws {
        let id = try makeEntry()
        groq.chat = ["openai/gpt-oss-20b": (200, "Bonjour le monde.")]
        let result = await pipeline { $0.outputLanguage = "French" }.run(id)
        XCTAssertEqual(result?.translatedTo, "French")
        XCTAssertEqual(result?.outcome, "Translated to French")

        let verbatim = try makeEntry()
        let exact = await pipeline { $0.outputLanguage = "French"; $0.preserveExactWording = true }.run(verbatim)
        XCTAssertEqual(exact?.outcome, "Exact wording, translated to French")
        XCTAssertTrue(groq.systemPrompts.last?.hasPrefix("You are a literal translator.") == true)
    }

    func testVocabularyCustomPromptAndDictationLanguageReachTheRequests() async throws {
        let id = try makeEntry()
        let result = await pipeline {
            $0.customVocabulary = "Aysha, FreeFlow\naysha"
            $0.customSystemPrompt = "MY PROMPT"
            $0.dictationLanguage = "de"
        }.run(id)
        let system = try XCTUnwrap(groq.systemPrompts.first)
        XCTAssertTrue(system.hasPrefix("MY PROMPT"))
        XCTAssertTrue(system.contains("The dictation is primarily in German"))
        XCTAssertTrue(system.hasSuffix("Aysha, FreeFlow"), "duplicates are dropped")
        XCTAssertTrue(groq.transcriptionBodies[0].contains("name=\"language\"\r\n\r\nde\r\n"))
        XCTAssertEqual(result?.prompt?.hasPrefix("Model: openai/gpt-oss-20b\n\n[System]\nMY PROMPT"), true)

        let auto = try makeEntry()
        await pipeline { $0.dictationLanguage = "" }.run(auto)
        XCTAssertFalse(groq.transcriptionBodies[1].contains("name=\"language\""), "auto-detect sends no language")
    }

    func testRateLimitedModelIsSkippedUntilItsCooldownEnds() async throws {
        groq.rateLimitHeaders = ["retry-after": "30"]
        groq.chat = ["openai/gpt-oss-20b": (429, ""), "qwen/qwen3.8-27b": (200, "Hello world.")]
        await pipeline().run(try makeEntry())
        XCTAssertTrue(cooldowns.isCoolingDown("openai/gpt-oss-20b"))
        XCTAssertFalse(cooldowns.isCoolingDown("openai/gpt-oss-20b", now: Date(timeIntervalSinceNow: 31)))

        // The next dictation goes straight to the fallback.
        let second = await pipeline().run(try makeEntry())
        XCTAssertEqual(second?.finalText, "Hello world.")
        XCTAssertEqual(groq.calls.suffix(2), ["transcribe", "chat:qwen/qwen3.8-27b"])

        // All limited: no cleanup request is sent, the transcript is used, and the wait is known.
        groq.chat["qwen/qwen3.8-27b"] = (429, "")
        groq.chat["openai/gpt-oss-120b"] = (429, "")
        await pipeline().run(try makeEntry())
        let callsBefore = groq.calls.count
        let third = await pipeline().run(try makeEntry())
        XCTAssertEqual(groq.calls.count, callsBefore + 1, "only the transcription is sent")
        XCTAssertEqual(third?.finalText, "um hello world")
        XCTAssertEqual(third?.cleanupFailed, true)
        let wait = try XCTUnwrap(third?.retryAt).timeIntervalSinceNow
        XCTAssertTrue((20...30).contains(wait), "the 30 second limit, less the time already passed")
    }

    func testEmptyAnswersFallThroughTheWholeChainAndAreLogged() async throws {
        let id = try makeEntry()
        groq.chat = ["openai/gpt-oss-20b": (200, ""), "qwen/qwen3.8-27b": (200, "<think>only thinking</think>"), "openai/gpt-oss-120b": (200, "Hello world.")]
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "Hello world.")
        XCTAssertEqual(groq.calls, ["transcribe", "chat:openai/gpt-oss-20b", "chat:qwen/qwen3.8-27b", "chat:openai/gpt-oss-120b"])
        let log = try XCTUnwrap(result?.requestLog)
        XCTAssertEqual(log.filter { $0.contains("HTTP 200") }.count, 4)
        XCTAssertFalse(log.joined().contains("hello world"), "the log never holds dictated text")
    }

    func testTranscriptionFallsBackToTurboWhenRateLimited() async throws {
        let id = try makeEntry()
        groq.transcriptionStatusByModel = ["whisper-large-v3": 429]
        groq.rateLimitBody = "Rate limit reached for model `whisper-large-v3` in organization `org_abc123` on seconds of audio per hour (ASH): Limit 7200, Used 7190, Requested 40. Please try again in 2m10s."
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.status, .done)
        XCTAssertEqual(groq.transcriptionModels, ["whisper-large-v3", "whisper-large-v3-turbo"])
        XCTAssertEqual(cooldowns.remaining("whisper-large-v3"), 130, accuracy: 2)
        let log = try XCTUnwrap(result?.requestLog).joined(separator: "\n")
        XCTAssertTrue(log.contains("seconds of audio per hour"))
        XCTAssertFalse(log.contains("org_abc123"), "the organisation ID is removed")

        // Both limited: the dictation fails with its audio kept and a time to retry.
        groq.transcriptionStatusByModel["whisper-large-v3-turbo"] = 429
        let failed = await pipeline().run(try makeEntry())
        XCTAssertEqual(failed?.status, .failed)
        XCTAssertEqual(failed?.error, "Groq rate limit reached (seconds of audio per hour) for whisper-large-v3-turbo.")
        XCTAssertNotNil(failed?.retryAt)
    }

    func testOnlyPressEnterSendsReturnWithoutText() async throws {
        let id = try makeEntry()
        groq.transcription = .success(transcriptionBody("Press enter."))
        let result = await pipeline().run(id)
        XCTAssertEqual(result?.finalText, "")
        XCTAssertEqual(result?.pressEnter, true)
        XCTAssertEqual(groq.calls, ["transcribe"])
    }

    func testGenuineThankYouIsKept() throws {
        XCTAssertEqual(try TranscriptionResponseParser.parse(transcriptionBody("Thank you.", noSpeech: 0.01)), "Thank you.")
    }
}

final class TextCoreTests: XCTestCase {
    func testPressEnterParsing() {
        XCTAssertEqual(TranscriptCommands.parsePressEnter("git status, press enter.", enabled: true).text, "git status")
        XCTAssertTrue(TranscriptCommands.parsePressEnter("Press Enter", enabled: true).pressEnter)
        XCTAssertFalse(TranscriptCommands.parsePressEnter("press enter to continue", enabled: true).pressEnter)
        XCTAssertFalse(TranscriptCommands.parsePressEnter("go, press enter", enabled: false).pressEnter)
    }

    func testTranslateCommandParsing() {
        func parse(_ text: String) -> [String]? {
            TranscriptCommands.parseTranslate(text).map { [$0.text, $0.language] }
        }
        XCTAssertEqual(parse("See you at noon, translate this to Spanish"), ["See you at noon", "Spanish"])
        XCTAssertEqual(parse("See you at noon. And translate that into french please."), ["See you at noon", "French"])
        XCTAssertEqual(parse("Translate to German: where is the station?"), ["where is the station?", "German"])
        XCTAssertEqual(parse("Good morning translate to mandarin"), ["Good morning", "Chinese"])
        XCTAssertNil(parse("Translate this to Spanish"), "alone it is just text")
        XCTAssertNil(parse("Please translate this to something friendlier"))
        XCTAssertNil(parse("I had to translate it to Spanish for my aunt yesterday"))
    }

    func testRateLimitDurations() {
        XCTAssertEqual(ModelCooldowns.parseDuration("12.5"), 12.5)
        XCTAssertEqual(ModelCooldowns.parseDuration("2m59.5s"), 179.5)
        XCTAssertEqual(ModelCooldowns.parseDuration("120ms"), 0.12)
        XCTAssertNil(ModelCooldowns.parseDuration("soon"))
        let daily = HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: 429, httpVersion: nil, headerFields: [
            "x-ratelimit-remaining-requests": "0", "x-ratelimit-reset-requests": "1h", "retry-after": "5",
        ])!
        XCTAssertEqual(ModelCooldowns.retryAfter(from: daily), 3600)
    }

    func testInsertionSpacing() {
        XCTAssertEqual(InsertionText.prepared("Hello.", textBeforeCursor: "Hi there."), " Hello. ")
        XCTAssertEqual(InsertionText.prepared("hello", textBeforeCursor: "Hi "), "hello")
        XCTAssertEqual(InsertionText.prepared("hello", textBeforeCursor: nil), "hello")
        XCTAssertEqual(InsertionText.prepared("hello", textBeforeCursor: "("), "hello")
        XCTAssertEqual(InsertionText.prepared("hello", textBeforeCursor: "line\n"), "hello")
    }

    func testThinkTagStripping() {
        XCTAssertEqual(GroqModel.stripThinkTags("<think>a</think>\n<think>b</think>Result"), "Result")
        XCTAssertEqual(GroqModel.stripThinkTags("<think>cut off"), "")
    }

    func testContextSection() {
        var entry = DictationEntry()
        XCTAssertEqual(DictationPipeline.contextSection(for: entry), "")
        entry.fieldHint = "a text field"
        entry.contextBefore = "Hi \"Aysha\","
        let section = DictationPipeline.contextSection(for: entry)
        XCTAssertTrue(section.hasPrefix("CONTEXT: \""))
        XCTAssertTrue(section.contains("'Aysha'"))
    }
}

final class StorageTests: XCTestCase {
    func testWAVHeaderAndRepair() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try WAVWriter(url: url, sampleRate: 16_000)
        writer.append(Data(count: 32_000))
        XCTAssertEqual(writer.duration, 1, accuracy: 0.001)

        // Not finished: the header still claims zero bytes, as after a crash.
        var data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, 44 + 32_000)
        XCTAssertEqual(data.subdata(in: 40..<44), Data([0, 0, 0, 0]))

        XCTAssertEqual(WAVFile.repairHeader(at: url) ?? 0, 1, accuracy: 0.001)
        data = try Data(contentsOf: url)
        XCTAssertEqual(data.subdata(in: 0..<44), WAVFile.header(sampleRate: 16_000, dataBytes: 32_000))
        XCTAssertNoThrow(try AVAudioFileProbe.frames(at: url))
    }

    func testInterruptedEntriesBecomeRetryable() throws {
        let store = HistoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: store.directory) }

        var recording = DictationEntry()
        let writer = try WAVWriter(url: store.audioURL(for: recording.id), sampleRate: 16_000)
        writer.append(Data(count: 32_000))
        store.save(recording)

        var processing = DictationEntry()
        processing.status = .processing
        store.save(processing)

        var live = DictationEntry()
        live.status = .processing
        store.save(live)
        store.markActive(live.id)

        var empty = DictationEntry()
        empty.createdAt = Date(timeIntervalSinceNow: -10)
        store.save(empty)

        store.recoverInterrupted()
        recording = try XCTUnwrap(store.entry(recording.id))
        XCTAssertEqual(recording.status, .recorded)
        XCTAssertEqual(recording.duration, 1, accuracy: 0.001)
        XCTAssertTrue(recording.canRetry)
        XCTAssertEqual(store.entry(processing.id)?.status, .failed)
        XCTAssertEqual(store.entry(live.id)?.status, .processing, "a request this process is running is not stale")
        XCTAssertNil(store.entry(empty.id), "a recording with no audio is dropped")
    }

    func testCompressionShrinksLongRecordingsAndSkipsShortOnes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        // Ten seconds of a synthetic 220 Hz tone at 16 kHz.
        let writer = try WAVWriter(url: url, sampleRate: 16_000)
        var pcm = Data(capacity: 320_000)
        for index in 0..<160_000 {
            let sample = Int16(sin(Double(index) * 2 * .pi * 220 / 16_000) * 12_000)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        writer.append(pcm)
        writer.finish()

        let compressed = try XCTUnwrap(AudioCompressor.compressedCopy(of: url))
        defer { try? FileManager.default.removeItem(at: compressed) }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: compressed.path)[.size] as? Int)
        XCTAssertLessThan(size, 320_000 / 4, "at least four times smaller")
        let decoded = try AVAudioFile(forReading: compressed)
        XCTAssertEqual(Double(decoded.length) / decoded.fileFormat.sampleRate, 10, accuracy: 0.3)

        XCTAssertNil(AudioCompressor.compressedCopy(of: url, minimumBytes: 1_000_000), "small files are sent as they are")

        // The upload names the compressed file correctly.
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).body")
        defer { try? FileManager.default.removeItem(at: body) }
        try GroqClient.writeMultipartBody(to: body, boundary: "B", fields: [], audioURL: compressed)
        let head = String(decoding: try Data(contentsOf: body).prefix(200), as: UTF8.self)
        XCTAssertTrue(head.contains("filename=\"audio.m4a\"\r\nContent-Type: audio/mp4"))
    }

    func testMultipartBodyContainsFieldsAndAudio() throws {
        let directory = FileManager.default.temporaryDirectory
        let audio = directory.appendingPathComponent("\(UUID().uuidString).wav")
        let body = directory.appendingPathComponent("\(UUID().uuidString).body")
        defer { [audio, body].forEach { try? FileManager.default.removeItem(at: $0) } }
        try Data("AUDIOBYTES".utf8).write(to: audio)
        try GroqClient.writeMultipartBody(to: body, boundary: "B", fields: [("model", "whisper-large-v3")], audioURL: audio)
        let text = try XCTUnwrap(String(data: Data(contentsOf: body), encoding: .utf8))
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\nwhisper-large-v3\r\n"))
        XCTAssertTrue(text.contains("filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\nAUDIOBYTES\r\n--B--\r\n"))
    }
}

import AVFoundation

/// Confirms a WAV file is readable by the system audio stack.
enum AVAudioFileProbe {
    static func frames(at url: URL) throws -> Int64 {
        try AVAudioFile(forReading: url).length
    }
}
