import AVFoundation
import Observation
import SwiftUI
import UIKit

/// Records in the app. This is the fallback for when the keyboard can't record on its
/// own: the keyboard opens `freeflow://record`, the result is saved for it, and it
/// inserts the text when the user returns to their app.
struct RecorderView: View {
    let request: AppModel.RecorderRequest
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = AppRecorder()

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                switch recorder.phase {
                case .idle, .recording:
                    Text(Self.time(recorder.elapsed))
                        .font(.system(size: 54, weight: .light).monospacedDigit())
                    Text(request.handoff?.selectedText != nil ? "Say how to rewrite the selected text" : "Listening…")
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await recorder.finish() }
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 96, height: 96)
                            .background(Color.accentColor, in: Circle())
                    }
                    .accessibilityLabel("Finish dictation")
                    .disabled(recorder.phase != .recording)
                case .processing:
                    ProgressView().controlSize(.large)
                    Text("Transcribing…").foregroundStyle(.secondary)
                case .finished(let entry):
                    result(entry)
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(message).multilineTextAlignment(.center)
                    Text("If audio was recorded it is saved in History, where you can retry.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity)
            .navigationTitle("Dictate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(recorder.isDone ? "Done" : "Cancel") {
                        recorder.cancelIfRecording()
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(recorder.phase == .recording)
        .task { await recorder.start(handoff: request.handoff) }
        .onDisappear {
            recorder.cancelIfRecording()
            model.refresh()
        }
    }

    @ViewBuilder private func result(_ entry: DictationEntry) -> some View {
        let text = entry.finalText ?? ""
        if text.isEmpty {
            Text(entry.outcome ?? "No speech detected").foregroundStyle(.secondary)
        } else {
            ScrollView {
                Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            if entry.cleanupFailed, let error = entry.error {
                Text("Not cleaned up: \(error)").font(.footnote).foregroundStyle(.orange)
            }
            Label(
                request.handoff != nil
                    ? "Copied. Swipe right along the bottom edge to go back; the FreeFlow keyboard will insert it."
                    : "Copied to the clipboard.",
                systemImage: "checkmark.circle.fill"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    static func time(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

@MainActor @Observable
final class AppRecorder {
    enum Phase: Equatable {
        case idle
        case recording
        case processing
        case finished(DictationEntry)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var elapsed: TimeInterval = 0

    private let store = HistoryStore.shared
    private var recorder: AVAudioRecorder?
    private var entryID: UUID?
    private var fromKeyboard = false
    private var ticker: Task<Void, Never>?

    var isDone: Bool {
        switch phase {
        case .finished, .failed: true
        default: false
        }
    }

    func start(handoff: RecordingHandoff?) async {
        guard phase == .idle else { return }
        guard !KeychainStore.loadAPIKey().isEmpty else {
            phase = .failed("Add your Groq API key on the Home tab first.")
            return
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            phase = .failed("FreeFlow needs microphone access. Allow it in Settings.")
            return
        }

        var entry = DictationEntry()
        entry.selectedText = handoff?.selectedText
        entry.contextBefore = handoff?.contextBefore
        entry.contextAfter = handoff?.contextAfter
        entry.fieldHint = handoff?.fieldHint
        fromKeyboard = handoff != nil

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let recorder = try AVAudioRecorder(url: store.audioURL(for: entry.id), settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
            guard recorder.record(forDuration: 300) else { throw GroqError.network("could not start recording") }
            self.recorder = recorder
        } catch {
            phase = .failed("Could not start recording: \(error.localizedDescription)")
            return
        }

        store.markActive(entry.id)
        store.save(entry)
        entryID = entry.id
        phase = .recording
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, let recorder = self.recorder else { return }
                if recorder.isRecording {
                    self.elapsed = recorder.currentTime
                } else if self.phase == .recording {
                    // The 5 minute limit stopped the recorder.
                    await self.finish()
                    return
                }
            }
        }
    }

    func finish() async {
        guard phase == .recording, let id = entryID, let recorder else { return }
        ticker?.cancel()
        let duration = max(recorder.currentTime, elapsed)
        recorder.stop()
        self.recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard var entry = store.entry(id) else { return }
        // From here the audio is safely on disk, whatever happens to the requests.
        entry.status = .recorded
        entry.duration = duration
        store.save(entry)
        phase = .processing

        guard var result = await DictationPipeline().run(id) else {
            phase = .failed("The recording could not be processed.")
            return
        }
        if result.status == .failed {
            phase = .failed(result.error ?? "Dictation failed.")
            return
        }
        if let text = result.finalText, !text.isEmpty {
            UIPasteboard.general.string = text
            if fromKeyboard {
                result.awaitingKeyboardInsert = true
                store.save(result)
            }
        }
        phase = .finished(result)
    }

    func cancelIfRecording() {
        guard phase == .recording, let id = entryID else { return }
        ticker?.cancel()
        recorder?.stop()
        recorder = nil
        store.markInactive(id)
        store.delete(id)
        phase = .idle
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
