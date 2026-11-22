import Foundation

/// The storage shared by the app and its keyboard extension.
enum AppGroup {
    /// Set per target in Info.plist from the `APP_GROUP_ID` build setting.
    static let identifier: String = {
        Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String ?? "group.com.example.freeflow"
    }()

    static let defaults: UserDefaults = UserDefaults(suiteName: identifier) ?? .standard

    /// The shared container, or a private fallback when the group is unavailable
    /// (a keyboard without Full Access, or unit tests).
    static let containerURL: URL = {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
            return url
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }()

    /// Which process this code runs in.
    static let isKeyboardExtension: Bool = Bundle.main.bundlePath.hasSuffix(".appex")
}
