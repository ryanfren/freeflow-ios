import Foundation

/// One dictation: its saved audio plus everything derived from it. The audio is written
/// before any network call, so a failed transcription or cleanup can always be retried.
struct DictationEntry: Codable, Identifiable, Equatable {
    enum Status: String, Codable {
        /// The microphone is open and audio is being written.
        case recording
        /// Audio is saved but nothing has been done with it yet.
        case recorded
        /// A transcription or cleanup request is in flight.
        case processing
        case done
        case failed
    }

    enum Owner: String, Codable {
        case app
        case keyboard
    }

    var id = UUID()
    var createdAt = Date()
    var updatedAt = Date()
    var status: Status = .recording
    /// The process currently recording or processing this entry.
    var owner: Owner = AppGroup.isKeyboardExtension ? .keyboard : .app
    var duration: TimeInterval = 0

    /// Text selected when recording started. Non-nil makes this an Edit Mode dictation:
    /// the speech is an instruction for rewriting the selection.
    var selectedText: String?
    /// Text around the cursor when recording started, used as cleanup context.
    var contextBefore: String?
    var contextAfter: String?
    /// A short description of the field (keyboard type and so on).
    var fieldHint: String?

    var rawTranscript: String?
    var finalText: String?
    /// Send Return after the text ("press enter" was spoken).
    var pressEnter = false
    /// Cleanup failed and `finalText` is the raw transcript; retrying redoes cleanup.
    var cleanupFailed = false
    /// How `finalText` was produced, for the history screen.
    var outcome: String?
    /// The language this dictation was translated into, if any.
    var translatedTo: String?
    /// The last cleanup request sent (model, system and user messages), for inspection.
    var prompt: String?
    /// One line per request made for this dictation (model, status, rate-limit figures).
    var requestLog: [String]?
    /// When a rate limit that stopped this dictation is expected to clear.
    var retryAt: Date?
    /// The last error, in user-readable form.
    var error: String?
    /// The text reached a text field.
    var inserted = false
    /// Recorded in the app on behalf of the keyboard, which inserts it when it next appears.
    var awaitingKeyboardInsert = false

    /// Finished while the keyboard was off screen; it offers the text when it returns.
    var readyForInsert: Bool?

    /// An Edit Mode instruction whose result is nothing, such as "delete this".
    var deletesSelection: Bool?
    /// The user dismissed the keyboard's offer to retry; History can still retry it.
    var retryDismissed: Bool?

    var isEdit: Bool { selectedText?.isEmpty == false }
    /// Something a retry could improve.
    var canRetry: Bool { status == .failed || status == .recorded || (status == .done && cleanupFailed) }
}

/// Entries live as one JSON file each (plus a WAV) in the App Group container, so the app
/// and the keyboard can both write without contending for a single index file.
final class HistoryStore {
    static let shared = HistoryStore(directory: AppGroup.containerURL.appendingPathComponent("History", isDirectory: true))

    /// Entries beyond this many are deleted, oldest first.
    static let maxEntries = 300
    /// Successful entries beyond this many lose their audio. Failed ones always keep it.
    static let maxSuccessfulAudio = 50
    /// A request owned by the other process is presumed dead after this long.
    static let staleAfter: TimeInterval = 150

    let directory: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Entries this process is recording or processing right now.
    private let activeLock = NSLock()
    private var activeIDs = Set<UUID>()

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func audioURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).wav")
    }

    private func metadataURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    func hasAudio(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: audioURL(for: id).path)
    }

    func save(_ entry: DictationEntry) {
        var entry = entry
        entry.updatedAt = Date()
        guard let data = try? encoder.encode(entry) else { return }
        try? data.write(to: metadataURL(for: entry.id), options: .atomic)
    }

    func entry(_ id: UUID) -> DictationEntry? {
        guard let data = try? Data(contentsOf: metadataURL(for: id)) else { return nil }
        return try? decoder.decode(DictationEntry.self, from: data)
    }

    /// All entries, newest first.
    func entries() -> [DictationEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(DictationEntry.self, from: Data(contentsOf: $0)) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: metadataURL(for: id))
        try? FileManager.default.removeItem(at: audioURL(for: id))
    }

    func deleteAll() {
        for entry in entries() where !isActive(entry.id) { delete(entry.id) }
    }

    // MARK: Liveness

    func markActive(_ id: UUID) {
        activeLock.lock(); activeIDs.insert(id); activeLock.unlock()
    }

    func markInactive(_ id: UUID) {
        activeLock.lock(); activeIDs.remove(id); activeLock.unlock()
    }

    func isActive(_ id: UUID) -> Bool {
        activeLock.lock(); defer { activeLock.unlock() }
        return activeIDs.contains(id)
    }

    /// Turns entries whose recording or request died with their process into retryable
    /// ones, repairing the WAV header of an unfinished recording. Returns the entries.
    @discardableResult
    func recoverInterrupted(now: Date = Date()) -> [DictationEntry] {
        let me: DictationEntry.Owner = AppGroup.isKeyboardExtension ? .keyboard : .app
        return entries().map { entry in
            guard entry.status == .recording || entry.status == .processing else { return entry }
            let dead = entry.owner == me
                ? !isActive(entry.id)
                : now.timeIntervalSince(entry.updatedAt) > Self.staleAfter
            guard dead else { return entry }

            var recovered = entry
            if entry.status == .recording {
                guard let duration = WAVFile.repairHeader(at: audioURL(for: entry.id)), duration > 0.2 else {
                    delete(entry.id)
                    return entry
                }
                recovered.duration = duration
                recovered.status = .recorded
                recovered.error = "Recording was interrupted. The audio is saved."
            } else {
                recovered.status = .failed
                recovered.error = "Processing was interrupted. The audio is saved."
            }
            save(recovered)
            return recovered
        }
        .filter { entry in self.entry(entry.id) != nil }
    }

    /// Enforces the retention limits.
    func prune() {
        let all = entries()
        for entry in all.dropFirst(Self.maxEntries) where !isActive(entry.id) {
            delete(entry.id)
        }
        let successful = all.prefix(Self.maxEntries).filter { $0.status == .done && !$0.cleanupFailed }
        for entry in successful.dropFirst(Self.maxSuccessfulAudio) {
            try? FileManager.default.removeItem(at: audioURL(for: entry.id))
        }
    }
}
