import AVFoundation
import Observation
import UIKit

/// What the dictation controller needs from the keyboard's view controller.
@MainActor
protocol KeyboardHost: AnyObject {
    var proxy: UITextDocumentProxy { get }
    var hasFullAccess: Bool { get }
    func openContainingApp(_ url: URL)
    func switchToPreviousKeyboard()
}

/// Asks iOS to keep the keyboard extension running for a short while after it leaves
/// the screen, so a request in flight can finish. iOS decides how long (typically up
/// to about 30 seconds) and may refuse.
final class BackgroundWindow: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)

    init(reason: String) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { [finished] expired in
            if expired {
                // Time is up (or was refused): release the waiting block.
                finished.signal()
            } else {
                finished.wait()
            }
        }
    }

    func end() {
        finished.signal()
    }
}

/// Drives one dictation at a time: microphone → saved WAV → Groq → text field.
@MainActor @Observable
final class DictationController {
    enum Phase: Equatable {
        /// The capture page is still loading.
        case preparing
        case idle
        /// Waiting for the microphone to open.
        case starting
        case recording
        case transcribing
        case cleaningUp
    }

    struct Banner: Equatable {
        enum Action: Equatable {
            case retry(UUID)
            case insert(UUID)
            case openApp
            case recordInApp
        }

        var text: String
        var isError = false
        var action: Action?
        /// When a rate limit behind this banner clears; shown as a countdown.
        var retryAt: Date?

        var actionTitle: String? {
            switch action {
            case .retry: "Retry"
            case .insert: "Insert"
            case .openApp: "Open FreeFlow"
            case .recordInApp: "Record in app"
            case nil: nil
            }
        }
    }

    /// Recordings are stopped and processed at this length.
    static let maxDuration: TimeInterval = 300
    /// Shorter recordings are treated as an accidental tap.
    static let minDuration: TimeInterval = 0.3
    /// A recording cut off by dismissing the keyboard is kept only if at least this long.
    static let minKeptWhenDismissed: TimeInterval = 2

    private(set) var phase = Phase.preparing
    /// Peak amplitude (0...1) of each audio chunk in this recording, oldest first.
    private(set) var levels: [Float] = []
    private(set) var elapsed: TimeInterval = 0
    private(set) var banner: Banner?
    /// Text is selected in the field, so the next dictation is an Edit Mode instruction.
    private(set) var willEditSelection = false
    /// The dictation being recorded or processed is an Edit Mode instruction. Fixed when
    /// recording starts, unlike `willEditSelection`, which follows the live selection.
    private(set) var currentIsEdit = false

    let microphone = WebMicrophone()
    weak var host: KeyboardHost?

    private let store = HistoryStore.shared
    private var entryID: UUID?
    private var writer: WAVWriter?
    private var startedInField: UUID?
    private var startTimeout: Task<Void, Never>?
    private var processing: Task<Void, Never>?
    private var isVisible = false
    private var autoRetry: Task<Void, Never>?
    /// Start recording once the capture page has loaded (the keyboard appeared before it did).
    private var startWhenReady = false

    init() {
        microphone.onEvent = { [unowned self] in handle($0) }
    }

    // MARK: Keyboard lifecycle

    func keyboardDidAppear() {
        isVisible = true
        guard let host, host.hasFullAccess else {
            banner = Banner(text: "Turn on Allow Full Access for FreeFlow in Settings", isError: true)
            return
        }
        Settings.keyboardLastSeenWithFullAccess = Date()
        selectionMayHaveChanged()

        let entries = store.recoverInterrupted()
        func isRecent(_ entry: DictationEntry) -> Bool { Date().timeIntervalSince(entry.updatedAt) < 600 }
        // A dictation recorded in the app on this keyboard's behalf.
        if let ready = entries.first(where: { $0.awaitingKeyboardInsert && $0.status == .done && !$0.inserted }), isRecent(ready) {
            deliver(ready, checkField: false)
            return
        }
        guard phase == .idle || phase == .preparing else { return }
        if banner?.action == nil {
            if let ready = entries.first(where: { $0.readyForInsert == true && $0.status == .done && !$0.inserted }), isRecent(ready) {
                // Finished after the keyboard was dismissed: the field may have changed, so ask.
                banner = Banner(text: "Your last dictation is ready", action: .insert(ready.id))
            } else if let pending = entries.first(where: {
                // An edit is tied to a selection that is probably gone, so it is not re-offered.
                $0.canRetry && $0.status != .done && !$0.isEdit && $0.retryDismissed != true
                    && !store.isActive($0.id) && isRecent($0)
            }) {
                // Something recent that did not finish: offer to pick it up.
                banner = Banner(text: pending.error ?? "A dictation did not finish", isError: true, action: .retry(pending.id))
            }
        }
        // With something waiting for a decision, don't start a new recording over it.
        guard Settings.autoStartEnabled, banner?.action == nil else { return }
        if phase == .idle {
            start()
        } else {
            startWhenReady = true
        }
    }

    func keyboardWillDisappear() {
        isVisible = false
        startWhenReady = false
        guard phase == .starting || phase == .recording else { return }
        // Recording cannot continue off screen. Keep the audio so it can still be used.
        startTimeout?.cancel()
        microphone.close()
        let duration = closeWriter()
        if let id = entryID, var entry = store.entry(id) {
            // Anything shorter is most likely a recording nobody meant to make.
            if duration >= Self.minKeptWhenDismissed {
                entry.status = .recorded
                entry.duration = duration
                entry.error = "The keyboard closed before this dictation finished"
                store.save(entry)
            } else {
                store.delete(id)
            }
            store.markInactive(id)
        }
        entryID = nil
        phase = .idle
    }

    func selectionMayHaveChanged() {
        willEditSelection = Settings.editModeEnabled && host?.proxy.selectedText?.isEmpty == false
    }

    // MARK: User actions

    func toggle() {
        switch phase {
        case .idle: start()
        case .starting, .recording: stop()
        case .preparing, .transcribing, .cleaningUp: break
        }
    }

    /// Discards the recording, or abandons the request in flight (its audio stays in history).
    func cancel() {
        switch phase {
        case .starting, .recording:
            startTimeout?.cancel()
            microphone.close()
            closeWriter()
            if let id = entryID {
                store.markInactive(id)
                store.delete(id)
            }
            entryID = nil
            phase = .idle
            haptic(.light)
        case .transcribing, .cleaningUp:
            processing?.cancel()
        case .preparing, .idle:
            break
        }
    }

    func dismissBanner() {
        autoRetry?.cancel()
        // Declined: stop offering it. It stays in History, where it can still be used.
        if case .insert(let id) = banner?.action, var entry = store.entry(id) {
            entry.readyForInsert = nil
            store.save(entry)
        }
        if case .retry(let id) = banner?.action, var entry = store.entry(id) {
            entry.retryDismissed = true
            store.save(entry)
        }
        banner = nil
    }

    func performBannerAction() {
        autoRetry?.cancel()
        guard let action = banner?.action else { return }
        banner = nil
        switch action {
        case .retry(let id):
            process(id)
        case .insert(let id):
            if let entry = store.entry(id) { deliver(entry, checkField: false) }
        case .openApp:
            host?.openContainingApp(URL(string: "freeflow://setup")!)
        case .recordInApp:
            captureContext().save()
            host?.openContainingApp(URL(string: "freeflow://record")!)
        }
    }

    // MARK: Recording

    private func start() {
        guard let host else { return }
        if !host.hasFullAccess {
            banner = Banner(text: "Turn on Allow Full Access for FreeFlow in Settings", isError: true)
            return
        }
        if KeychainStore.loadAPIKey().isEmpty {
            banner = Banner(text: "Add your Groq API key in FreeFlow", isError: true, action: .openApp)
            return
        }
        if AVAudioApplication.shared.recordPermission != .granted {
            banner = Banner(text: "Allow the microphone in FreeFlow", isError: true, action: .openApp)
            return
        }

        let context = captureContext()
        var entry = DictationEntry()
        entry.selectedText = context.selectedText
        entry.contextBefore = context.contextBefore
        entry.contextAfter = context.contextAfter
        entry.fieldHint = context.fieldHint
        store.markActive(entry.id)
        store.save(entry)

        entryID = entry.id
        currentIsEdit = entry.isEdit
        startedInField = host.proxy.documentIdentifier
        banner = nil
        levels = []
        elapsed = 0
        phase = .starting
        microphone.open()

        startTimeout?.cancel()
        startTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.phase == .starting else { return }
            self.microphoneFailed("timed out")
        }
    }

    private func stop() {
        startTimeout?.cancel()
        microphone.close()
        finishRecording(note: nil)
    }

    private func handle(_ event: MicEvent) {
        switch (event, phase) {
        case (.ready, .preparing):
            phase = .idle
            if startWhenReady, isVisible {
                startWhenReady = false
                start()
            }
        case (.live(let sampleRate), .starting):
            guard let id = entryID else { return microphone.close() }
            startTimeout?.cancel()
            do {
                writer = try WAVWriter(url: store.audioURL(for: id), sampleRate: Int(sampleRate))
                phase = .recording
                haptic(.medium)
            } catch {
                microphone.close()
                microphoneFailed("could not save audio")
            }
        case (.audio(let pcm, let level), .recording):
            guard let writer else { return }
            writer.append(pcm)
            levels.append(level)
            if levels.count > 120 { levels.removeFirst(levels.count - 120) }
            elapsed = writer.duration
            if elapsed >= Self.maxDuration {
                microphone.close()
                finishRecording(note: "Stopped at the 5 minute limit")
            }
        case (.live, _):
            // Opened after the dictation it was meant for was stopped.
            microphone.close()
        case (.ended(let reason), .starting):
            guard reason != "closed", reason != "reopened" else { break }
            startTimeout?.cancel()
            microphoneFailed(reason)
        case (.ended(let reason), .recording):
            // "closed" answers our own `close()`, which has been dealt with already.
            guard reason != "closed", reason != "reopened" else { break }
            finishRecording(note: "Microphone stopped early (\(reason))")
        default:
            break
        }
    }

    /// The in-keyboard microphone did not open: fall back to recording in the app.
    private func microphoneFailed(_ reason: String) {
        microphone.close()
        closeWriter()
        if let id = entryID {
            store.markInactive(id)
            store.delete(id)
        }
        entryID = nil
        phase = .idle
        banner = Banner(text: "Can't record in the keyboard (\(reason))", isError: true, action: .recordInApp)
    }

    private func finishRecording(note: String?) {
        let duration = closeWriter()
        guard let id = entryID else {
            phase = .idle
            return
        }
        entryID = nil
        guard duration >= Self.minDuration, var entry = store.entry(id) else {
            store.markInactive(id)
            store.delete(id)
            phase = .idle
            return
        }
        haptic(.light)
        // From here the audio is safely on disk, whatever happens to the requests.
        entry.status = .recorded
        entry.duration = duration
        store.save(entry)
        if let note { banner = Banner(text: note) }
        process(id)
    }

    @discardableResult
    private func closeWriter() -> TimeInterval {
        guard let writer else { return 0 }
        writer.finish()
        self.writer = nil
        return writer.duration
    }

    // MARK: Processing

    private func process(_ id: UUID) {
        guard phase == .idle || phase == .recording || phase == .starting else { return }
        phase = .transcribing
        currentIsEdit = store.entry(id)?.isEdit ?? false
        store.markActive(id)
        // Lets the request finish if the keyboard is dismissed before the text comes back.
        let window = BackgroundWindow(reason: "Finishing a dictation")
        processing = Task { [weak self] in
            let pipeline = DictationPipeline()
            let result = await pipeline.run(id) { stage in
                self?.phase = stage == .transcribing ? .transcribing : .cleaningUp
            }
            defer { window.end() }
            guard let self else { return }
            self.phase = .idle
            guard let result else { return }
            self.completed(result)
        }
    }

    /// A dictation stopped by a rate limit retries by itself once the limit clears, as
    /// long as its banner is still showing.
    private func scheduleAutoRetry(_ entry: DictationEntry) {
        autoRetry?.cancel()
        guard let retryAt = entry.retryAt else { return }
        let wait = retryAt.timeIntervalSinceNow + 0.5
        guard wait < 120 else { return }
        let id = entry.id
        autoRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(wait, 0)))
            guard !Task.isCancelled, let self, self.isVisible, self.phase == .idle,
                  self.banner?.action == .retry(id) else { return }
            self.banner = nil
            self.process(id)
        }
    }

    private func completed(_ entry: DictationEntry) {
        switch entry.status {
        case .failed:
            haptic(.rigid)
            banner = Banner(text: entry.error ?? "Dictation failed", isError: true, action: .retry(entry.id), retryAt: entry.retryAt)
            scheduleAutoRetry(entry)
        case .done:
            deliver(entry, checkField: true)
        case .recording, .recorded, .processing:
            break
        }
    }

    /// Puts the entry's text into the focused field, or offers to when that is not safe.
    private func deliver(_ entry: DictationEntry, checkField: Bool) {
        var entry = entry
        entry.awaitingKeyboardInsert = false
        let text = entry.finalText ?? ""
        let removesSelection = entry.isEdit && entry.deletesSelection == true
        guard !text.isEmpty || entry.pressEnter || removesSelection else {
            store.save(entry)
            banner = Banner(text: entry.outcome ?? "No speech detected")
            return
        }
        guard let host, isVisible else {
            // Remembered on disk too, in case this process is gone before the keyboard returns.
            entry.readyForInsert = true
            store.save(entry)
            banner = Banner(text: "Your last dictation is ready", action: .insert(entry.id))
            return
        }
        entry.readyForInsert = nil
        let proxy = host.proxy
        if checkField {
            let movedField = startedInField != nil && proxy.documentIdentifier != startedInField
            let lostSelection = entry.isEdit && proxy.selectedText?.isEmpty != false
            if movedField || lostSelection {
                store.save(entry)
                banner = Banner(
                    text: lostSelection ? "Selection changed. Insert the rewrite here?" : "Field changed. Insert here?",
                    action: .insert(entry.id)
                )
                return
            }
        }

        if removesSelection {
            // The instruction was to delete the selection.
            if proxy.selectedText?.isEmpty == false { proxy.deleteBackward() }
        } else if text.isEmpty {
            // Only "press enter" was spoken.
        } else if entry.isEdit {
            // Inserting replaces the current selection.
            proxy.insertText(text)
        } else {
            proxy.insertText(InsertionText.prepared(text, textBeforeCursor: proxy.documentContextBeforeInput))
        }
        if entry.pressEnter { proxy.insertText("\n") }
        entry.inserted = true
        store.save(entry)
        haptic(.light)

        if entry.cleanupFailed {
            // The words are in the field as spoken; only the tidy-up is missing.
            banner = Banner(
                text: "Inserted as spoken. \(entry.error ?? "Cleanup failed.")",
                isError: true,
                retryAt: entry.retryAt
            )
            return
        }
        if banner?.isError == true { banner = nil }
        // The job is done: give the user their typing keyboard back.
        if Settings.switchBackEnabled, banner == nil {
            host.switchToPreviousKeyboard()
        }
    }

    // MARK: Context

    private func captureContext() -> RecordingHandoff {
        guard let proxy = host?.proxy else { return RecordingHandoff() }
        let selection = Settings.editModeEnabled ? proxy.selectedText : nil
        return RecordingHandoff(
            selectedText: selection?.isEmpty == false ? selection : nil,
            contextBefore: proxy.documentContextBeforeInput,
            contextAfter: proxy.documentContextAfterInput,
            fieldHint: Self.fieldHint(for: proxy)
        )
    }

    static func fieldHint(for proxy: UITextDocumentProxy) -> String {
        switch proxy.keyboardType ?? .default {
        case .emailAddress: return "an email address field"
        case .URL, .webSearch: return "a web address or search field"
        case .twitter: return "a social media post field"
        default: break
        }
        switch proxy.returnKeyType ?? .default {
        case .send: return "a chat message field (the return key sends)"
        case .search, .google, .yahoo: return "a search field"
        case .go: return "a short command or address field"
        default: return "a text field"
        }
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard Settings.hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}
