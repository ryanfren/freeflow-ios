import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var preserveExactWording = Settings.preserveExactWording
    @State private var pressEnter = Settings.pressEnterCommandEnabled
    @State private var editMode = Settings.editModeEnabled
    @State private var haptics = Settings.hapticsEnabled
    @State private var sounds = Settings.soundsEnabled
    @State private var autoStart = Settings.autoStartEnabled
    @State private var switchBack = Settings.switchBackEnabled
    @State private var dictationLanguage = Settings.dictationLanguage
    @State private var outputLanguage = Settings.outputLanguage
    @State private var translateCommand = Settings.translateCommandEnabled
    @State private var confirmingKeyRemoval = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Preserve exact wording", isOn: $preserveExactWording)
                        .onChange(of: preserveExactWording) { _, value in Settings.preserveExactWording = value }
                    NavigationLink("Custom vocabulary") { VocabularyView() }
                    NavigationLink("Cleanup prompt") { CleanupPromptView() }
                } header: {
                    Text("Cleanup")
                } footer: {
                    Text("Off: an LLM removes filler, fixes punctuation, and applies self-corrections. On: the transcript is inserted as spoken.")
                }

                Section {
                    Picker("I speak", selection: $dictationLanguage) {
                        Text("Auto-detect").tag("")
                        ForEach(Languages.all, id: \.code) { Text($0.name).tag($0.code) }
                    }
                    .onChange(of: dictationLanguage) { _, value in Settings.dictationLanguage = value }
                    Picker("Translate everything to", selection: $outputLanguage) {
                        Text("Off").tag("")
                        ForEach(Languages.all, id: \.code) { Text($0.name).tag($0.name) }
                    }
                    .onChange(of: outputLanguage) { _, value in Settings.outputLanguage = value }
                    Toggle("“Translate this to…” command", isOn: $translateCommand)
                        .onChange(of: translateCommand) { _, value in Settings.translateCommandEnabled = value }
                } header: {
                    Text("Languages")
                } footer: {
                    Text("With the command on, start or end a dictation with “translate this to Spanish” and that one dictation comes back in Spanish.")
                }

                Section {
                    Toggle("Edit Mode", isOn: $editMode)
                        .onChange(of: editMode) { _, value in Settings.editModeEnabled = value }
                    Toggle("“Press enter” command", isOn: $pressEnter)
                        .onChange(of: pressEnter) { _, value in Settings.pressEnterCommandEnabled = value }
                    NavigationLink("Voice macros") { MacrosView() }
                } header: {
                    Text("Voice commands")
                } footer: {
                    Text("Edit Mode: select text, then dictate how to rewrite it. Ending a dictation with “press enter” sends Return after the text.")
                }

                Section {
                    Toggle("Start listening when the keyboard opens", isOn: $autoStart)
                        .onChange(of: autoStart) { _, value in Settings.autoStartEnabled = value }
                    Toggle("Return to previous keyboard after inserting", isOn: $switchBack)
                        .onChange(of: switchBack) { _, value in Settings.switchBackEnabled = value }
                    Toggle("Haptics", isOn: $haptics)
                        .onChange(of: haptics) { _, value in Settings.hapticsEnabled = value }
                    Toggle("Start and stop sounds", isOn: $sounds)
                        .onChange(of: sounds) { _, value in Settings.soundsEnabled = value }
                } header: {
                    Text("Keyboard")
                } footer: {
                    Text("With both on: switch to FreeFlow, talk, tap the checkmark, and you are back on your usual keyboard.")
                }

                Section {
                    LabeledContent("Transcription", value: GroqModel.transcription)
                    LabeledContent("Cleanup", value: GroqModel.cleanupPrimary.id)
                    LabeledContent("Cleanup fallback", value: GroqModel.cleanupFallback.id)
                    if model.hasAPIKey {
                        Button("Remove API key", role: .destructive) { confirmingKeyRemoval = true }
                    } else {
                        Text("No API key. Add one on the Home tab.").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Groq")
                }

                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                } footer: {
                    Text("An iOS port of FreeFlow by Zach Latta (MIT). In-keyboard recording adapted from InPlace and Hex (MIT).")
                }
            }
            .navigationTitle("Settings")
            .confirmationDialog("Remove the Groq API key from this iPhone?", isPresented: $confirmingKeyRemoval, titleVisibility: .visible) {
                Button("Remove key", role: .destructive) { model.removeAPIKey() }
            }
        }
    }
}

struct VocabularyView: View {
    @State private var vocabulary = Settings.customVocabulary

    var body: some View {
        Form {
            Section {
                TextEditor(text: $vocabulary)
                    .frame(minHeight: 220)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onChange(of: vocabulary) { _, value in Settings.customVocabulary = value }
            } footer: {
                Text("Names, jargon and product terms, separated by commas or new lines. Cleanup uses these exact spellings when it hears something close.")
            }
        }
        .navigationTitle("Custom vocabulary")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct CleanupPromptView: View {
    @State private var prompt = Settings.customSystemPrompt.isEmpty ? Prompts.defaultSystemPrompt : Settings.customSystemPrompt

    private var isCustom: Bool {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines) != Prompts.defaultSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $prompt)
                    .font(.footnote.monospaced())
                    .frame(minHeight: 360)
                    .onChange(of: prompt) { _, _ in
                        // An unchanged or emptied prompt means "use the default".
                        Settings.customSystemPrompt = isCustom ? prompt.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    }
            } header: {
                Text(isCustom ? "Custom prompt" : "Default prompt (\(Prompts.defaultSystemPromptDate))")
            } footer: {
                Text("The instructions the cleanup model follows. Vocabulary and translation instructions are added after it automatically. Clearing the text restores the default.")
            }
            if isCustom {
                Section {
                    Button("Reset to default", role: .destructive) { prompt = Prompts.defaultSystemPrompt }
                }
            }
        }
        .navigationTitle("Cleanup prompt")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct MacrosView: View {
    @State private var macros = Settings.voiceMacros
    @State private var editing: VoiceMacro?

    var body: some View {
        List {
            Section {
                ForEach(macros) { macro in
                    Button { editing = macro } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("“\(macro.command)”").foregroundStyle(.primary)
                            Text(macro.payload).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .onDelete { offsets in
                    macros.remove(atOffsets: offsets)
                    Settings.voiceMacros = macros
                }
            } footer: {
                Text("When a whole dictation matches a macro's phrase, its text is inserted instead, with no cleanup.")
            }
        }
        .navigationTitle("Voice macros")
        .toolbar {
            Button("Add", systemImage: "plus") { editing = VoiceMacro(command: "", payload: "") }
        }
        .sheet(item: $editing) { macro in
            MacroEditor(macro: macro) { saved in
                if let index = macros.firstIndex(where: { $0.id == saved.id }) {
                    macros[index] = saved
                } else {
                    macros.append(saved)
                }
                Settings.voiceMacros = macros
            }
        }
    }
}

private struct MacroEditor: View {
    @State var macro: VoiceMacro
    let onSave: (VoiceMacro) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("When I say") {
                    TextField("my address", text: $macro.command)
                        .textInputAutocapitalization(.never)
                }
                Section("Type") {
                    TextField("1 Example Street, Springfield", text: $macro.payload, axis: .vertical)
                        .lineLimit(3...10)
                }
            }
            .navigationTitle("Voice macro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        macro.command = macro.command.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(macro)
                        dismiss()
                    }
                    .disabled(macro.command.trimmingCharacters(in: .whitespaces).isEmpty || macro.payload.isEmpty)
                }
            }
        }
    }
}
