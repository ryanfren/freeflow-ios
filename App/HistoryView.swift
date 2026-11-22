import AVFoundation
import SwiftUI
import UIKit

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingClear = false

    var body: some View {
        NavigationStack {
            Group {
                if model.entries.isEmpty {
                    ContentUnavailableView(
                        "No dictations yet",
                        systemImage: "waveform",
                        description: Text("Every dictation is saved here with its audio, so a failed one can be retried.")
                    )
                } else {
                    List {
                        ForEach(model.entries) { entry in
                            NavigationLink(value: entry.id) {
                                EntryRow(entry: entry, retrying: model.retrying.contains(entry.id))
                            }
                            .swipeActions {
                                Button("Delete", role: .destructive) { model.delete(entry.id) }
                                if entry.canRetry {
                                    Button("Retry") { Task { await model.retry(entry.id) } }.tint(.accentColor)
                                }
                            }
                        }
                    }
                    .refreshable { model.refresh() }
                }
            }
            .navigationTitle("History")
            .navigationDestination(for: UUID.self) { EntryDetailView(id: $0) }
            .toolbar {
                if !model.entries.isEmpty {
                    Button("Clear", role: .destructive) { confirmingClear = true }
                }
            }
            .confirmationDialog("Delete all dictations and their audio?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Delete all", role: .destructive) { model.deleteAll() }
            }
        }
    }
}

private struct EntryRow: View {
    let entry: DictationEntry
    let retrying: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary)
                .lineLimit(2)
                .foregroundStyle(entry.status == .failed ? .secondary : .primary)
            HStack(spacing: 6) {
                if retrying {
                    ProgressView().controlSize(.mini)
                    Text("Retrying…")
                } else {
                    statusLabel
                }
                Text("·")
                Text(entry.createdAt, format: .relative(presentation: .named))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var summary: String {
        if let text = entry.finalText, !text.isEmpty { return text }
        if let raw = entry.rawTranscript, !raw.isEmpty { return raw }
        return entry.error ?? entry.outcome ?? "Recording"
    }

    @ViewBuilder private var statusLabel: some View {
        switch entry.status {
        case .failed:
            Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .recorded:
            Label("Not processed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .recording:
            Text("Recording")
        case .processing:
            Text("Processing")
        case .done:
            if entry.cleanupFailed {
                Label("No cleanup", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Text(entry.outcome ?? "Done")
            }
        }
    }
}

struct EntryDetailView: View {
    let id: UUID
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVAudioPlayer?

    private var entry: DictationEntry? { model.entries.first { $0.id == id } }

    var body: some View {
        if let entry {
            List {
                if let error = entry.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                if let selected = entry.selectedText, entry.isEdit {
                    textSection("Selected text", selected)
                }
                if let text = entry.finalText, !text.isEmpty {
                    textSection(entry.isEdit ? "Rewrite" : "Result", text)
                }
                if let raw = entry.rawTranscript, !raw.isEmpty, raw != entry.finalText {
                    textSection(entry.isEdit ? "Spoken instruction" : "Raw transcript", raw)
                }

                Section {
                    if model.retrying.contains(id) {
                        HStack { ProgressView(); Text("Retrying…") }
                    } else if model.store.hasAudio(id) {
                        if entry.canRetry {
                            Button { Task { await model.retry(id) } } label: {
                                Label(entry.rawTranscript == nil ? "Retry transcription" : "Retry cleanup", systemImage: "arrow.clockwise")
                            }
                        }
                        Button { Task { await model.retry(id, retranscribe: true) } } label: {
                            Label("Transcribe again from audio", systemImage: "waveform")
                        }
                        Button { togglePlayback() } label: {
                            Label(player?.isPlaying == true ? "Stop" : "Play audio", systemImage: player?.isPlaying == true ? "stop.fill" : "play.fill")
                        }
                    } else if entry.canRetry, entry.rawTranscript != nil {
                        Button { Task { await model.retry(id) } } label: {
                            Label("Retry cleanup", systemImage: "arrow.clockwise")
                        }
                    }
                } footer: {
                    Text(model.store.hasAudio(id) ? "Audio saved (\(Int(entry.duration.rounded()))s)." : "The audio for this dictation has been cleared.")
                }

                if let prompt = entry.prompt, !prompt.isEmpty {
                    Section {
                        DisclosureGroup("Prompt sent to the model") {
                            Text(prompt)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            Button { UIPasteboard.general.string = prompt } label: {
                                Label("Copy prompt", systemImage: "doc.on.doc")
                            }
                        }
                    }
                }

                if let log = entry.requestLog, !log.isEmpty {
                    Section {
                        DisclosureGroup("Request log") {
                            Text(log.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            Button { UIPasteboard.general.string = log.joined(separator: "\n") } label: {
                                Label("Copy log", systemImage: "doc.on.doc")
                            }
                        }
                    } footer: {
                        Text("What was asked of Groq and what it answered: models, status codes and rate-limit figures. No dictated text.")
                    }
                }

                Section {
                    LabeledContent("When", value: entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let outcome = entry.outcome { LabeledContent("Outcome", value: outcome) }
                    if let language = entry.translatedTo { LabeledContent("Translated to", value: language) }
                    LabeledContent("Inserted", value: entry.inserted ? "Yes" : "No")
                    if let hint = entry.fieldHint { LabeledContent("Field", value: hint) }
                }

                Section {
                    Button("Delete", role: .destructive) {
                        model.delete(id)
                        dismiss()
                    }
                }
            }
            .navigationTitle("Dictation")
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear { player?.stop() }
        } else {
            ContentUnavailableView("Deleted", systemImage: "trash")
        }
    }

    private func textSection(_ title: String, _ text: String) -> some View {
        Section(title) {
            Text(text).textSelection(.enabled)
            Button { UIPasteboard.general.string = text } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
    }

    private func togglePlayback() {
        if player?.isPlaying == true {
            player?.stop()
            player = nil
            return
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player = try? AVAudioPlayer(contentsOf: model.store.audioURL(for: id))
        player?.play()
    }
}
