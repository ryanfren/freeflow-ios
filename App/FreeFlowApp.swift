import AVFoundation
import Observation
import SwiftUI

@main
struct FreeFlowApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TabView(selection: $model.tab) {
                Tab("Home", systemImage: "mic.fill", value: AppModel.TabID.home) {
                    HomeView()
                }
                Tab("History", systemImage: "clock.arrow.circlepath", value: AppModel.TabID.history) {
                    HistoryView()
                }
                Tab("Settings", systemImage: "gearshape", value: AppModel.TabID.settings) {
                    SettingsView()
                }
            }
            .environment(model)
            .sheet(item: $model.recorderRequest) { request in
                RecorderView(request: request)
                    .environment(model)
            }
            .onOpenURL { model.open($0) }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { model.refresh() }
            }
        }
    }
}

@MainActor @Observable
final class AppModel {
    enum TabID: Hashable {
        case home, history, settings
    }

    struct RecorderRequest: Identifiable {
        let id = UUID()
        /// Context from the keyboard, when it asked the app to record on its behalf.
        var handoff: RecordingHandoff?
    }

    var tab = TabID.home
    var recorderRequest: RecorderRequest?

    private(set) var entries: [DictationEntry] = []
    private(set) var hasAPIKey = false
    private(set) var microphonePermission = AVAudioApplication.shared.recordPermission
    private(set) var keyboardAdded = false
    private(set) var keyboardSeenWithFullAccess = false
    /// Entries with a retry in flight.
    private(set) var retrying = Set<UUID>()

    let store = HistoryStore.shared

    var setupComplete: Bool {
        hasAPIKey && microphonePermission == .granted && keyboardAdded && keyboardSeenWithFullAccess
    }

    func refresh() {
        hasAPIKey = !KeychainStore.loadAPIKey().isEmpty
        microphonePermission = AVAudioApplication.shared.recordPermission
        let keyboardID = (Bundle.main.bundleIdentifier ?? "") + ".keyboard"
        let enabled = UserDefaults.standard.object(forKey: "AppleKeyboards") as? [String] ?? []
        keyboardAdded = enabled.contains(keyboardID)
        keyboardSeenWithFullAccess = Settings.keyboardLastSeenWithFullAccess != nil
        entries = store.recoverInterrupted()
    }

    func open(_ url: URL) {
        guard url.scheme == "freeflow" else { return }
        switch url.host {
        case "record":
            recorderRequest = RecorderRequest(handoff: RecordingHandoff.take())
        default:
            tab = .home
        }
    }

    func requestMicrophone() async {
        _ = await AVAudioApplication.requestRecordPermission()
        refresh()
    }

    func saveAPIKey(_ key: String) async -> Bool {
        let client = GroqClient(apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines))
        guard await client.validateKey() else { return false }
        KeychainStore.saveAPIKey(key)
        refresh()
        return true
    }

    func removeAPIKey() {
        KeychainStore.saveAPIKey("")
        refresh()
    }

    /// Re-runs the pipeline from the saved audio (or from the saved transcript, when
    /// only cleanup failed).
    func retry(_ id: UUID, retranscribe: Bool = false) async {
        guard !retrying.contains(id) else { return }
        retrying.insert(id)
        await DictationPipeline().run(id, retranscribe: retranscribe)
        retrying.remove(id)
        refresh()
    }

    func delete(_ id: UUID) {
        store.delete(id)
        refresh()
    }

    func deleteAll() {
        store.deleteAll()
        refresh()
    }
}
