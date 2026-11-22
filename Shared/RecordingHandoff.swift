import Foundation

/// Context handed to the app when recording has to happen there instead of in the keyboard.
struct RecordingHandoff: Codable {
    var selectedText: String?
    var contextBefore: String?
    var contextAfter: String?
    var fieldHint: String?
    var createdAt = Date()

    private static let key = "recording_handoff"

    func save() {
        AppGroup.defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    /// The handoff, if one was left in the last couple of minutes; clears it.
    static func take() -> RecordingHandoff? {
        defer { AppGroup.defaults.removeObject(forKey: key) }
        guard let data = AppGroup.defaults.data(forKey: key),
              let handoff = try? JSONDecoder().decode(RecordingHandoff.self, from: data),
              Date().timeIntervalSince(handoff.createdAt) < 120 else { return nil }
        return handoff
    }
}
