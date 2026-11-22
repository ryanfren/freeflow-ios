import SwiftUI
import UIKit

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var apiKey = ""
    @State private var checkingKey = false
    @State private var keyError: String?
    @State private var practice = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    apiKeyStep
                    microphoneStep
                    keyboardStep
                } header: {
                    Text("Setup")
                } footer: {
                    Text("Full Access lets the keyboard reach Groq and the microphone. FreeFlow has no server: audio and text go only to Groq, with your key.")
                }

                Section {
                    TextField("Switch to the FreeFlow keyboard with the globe key, then tap the mic", text: $practice, axis: .vertical)
                        .lineLimit(3...8)
                } header: {
                    Text("Try it")
                } footer: {
                    Text("Select text here and dictate an instruction such as “make this shorter” to try Edit Mode.")
                }

                Section {
                    Button {
                        model.recorderRequest = .init(handoff: nil)
                    } label: {
                        Label("Dictate to clipboard", systemImage: "doc.on.clipboard")
                    }
                    .disabled(!model.hasAPIKey)
                } footer: {
                    Text("Records here in the app. Use it when the keyboard can't record.")
                }
            }
            .navigationTitle("FreeFlow")
        }
    }

    // MARK: Steps

    @ViewBuilder private var apiKeyStep: some View {
        if model.hasAPIKey {
            StepRow(done: true, title: "Groq API key saved")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                StepRow(done: false, title: "Add your Groq API key", detail: "Create a free key at console.groq.com/keys")
                SecureField("gsk_…", text: $apiKey)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let keyError {
                    Text(keyError).font(.footnote).foregroundStyle(.red)
                }
                Button {
                    Task {
                        checkingKey = true
                        keyError = await model.saveAPIKey(apiKey) ? nil : "Groq did not accept that key. Check it and your connection."
                        checkingKey = false
                        if keyError == nil { apiKey = "" }
                    }
                } label: {
                    if checkingKey { ProgressView() } else { Text("Save key") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty || checkingKey)
            }
        }
    }

    @ViewBuilder private var microphoneStep: some View {
        switch model.microphonePermission {
        case .granted:
            StepRow(done: true, title: "Microphone allowed")
        case .denied:
            StepRow(done: false, title: "Allow the microphone", detail: "It was declined. Turn it on in Settings.") {
                Button("Open Settings") { openSettings() }
            }
        default:
            StepRow(done: false, title: "Allow the microphone", detail: "The keyboard can't ask, so the app does.") {
                Button("Allow") { Task { await model.requestMicrophone() } }
            }
        }
    }

    @ViewBuilder private var keyboardStep: some View {
        if model.keyboardAdded && model.keyboardSeenWithFullAccess {
            StepRow(done: true, title: "Keyboard added with Full Access")
        } else if model.keyboardAdded {
            StepRow(
                done: false,
                title: "Turn on Allow Full Access",
                detail: "In Settings › Keyboards, turn on Allow Full Access, then open the FreeFlow keyboard once in the field below."
            ) {
                Button("Open Settings") { openSettings() }
            }
        } else {
            StepRow(
                done: false,
                title: "Add the FreeFlow keyboard",
                detail: "In Settings › Keyboards, turn on FreeFlow and Allow Full Access."
            ) {
                Button("Open Settings") { openSettings() }
            }
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct StepRow<Accessory: View>: View {
    let done: Bool
    let title: String
    var detail: String?
    @ViewBuilder var accessory: Accessory

    init(done: Bool, title: String, detail: String? = nil, @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.done = done
        self.title = title
        self.detail = detail
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.green : Color.secondary)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                accessory
                    .buttonStyle(.bordered)
                    .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
