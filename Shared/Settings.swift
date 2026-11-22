import Foundation

struct VoiceMacro: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// What you say.
    var command: String
    /// What gets typed.
    var payload: String
}

/// User settings, stored in the App Group so the keyboard sees what the app saves.
enum Settings {
    private static var defaults: UserDefaults { AppGroup.defaults }

    /// Skip LLM cleanup and insert the transcript as spoken.
    static var preserveExactWording: Bool {
        get { defaults.bool(forKey: "preserve_exact_wording") }
        set { defaults.set(newValue, forKey: "preserve_exact_wording") }
    }

    /// Saying "press enter" at the end of a dictation sends Return after the text.
    static var pressEnterCommandEnabled: Bool {
        get { defaults.object(forKey: "press_enter_command_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "press_enter_command_enabled") }
    }

    /// Dictating with text selected rewrites the selection by spoken instruction.
    static var editModeEnabled: Bool {
        get { defaults.object(forKey: "edit_mode_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "edit_mode_enabled") }
    }

    static var hapticsEnabled: Bool {
        get { defaults.object(forKey: "haptics_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "haptics_enabled") }
    }

    /// Begin recording as soon as the keyboard appears.
    static var autoStartEnabled: Bool {
        get { defaults.object(forKey: "auto_start_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "auto_start_enabled") }
    }

    /// Hand back to the previous keyboard once the text has been inserted.
    static var switchBackEnabled: Bool {
        get { defaults.object(forKey: "switch_back_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "switch_back_enabled") }
    }

    static var soundsEnabled: Bool {
        get { defaults.object(forKey: "sounds_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "sounds_enabled") }
    }

    /// Names and jargon cleanup must spell exactly; separated by commas or new lines.
    static var customVocabulary: String {
        get { defaults.string(forKey: "custom_vocabulary") ?? "" }
        set { defaults.set(newValue, forKey: "custom_vocabulary") }
    }

    /// Replaces the default cleanup system prompt when not empty.
    static var customSystemPrompt: String {
        get { defaults.string(forKey: "custom_system_prompt") ?? "" }
        set { defaults.set(newValue, forKey: "custom_system_prompt") }
    }

    /// Whisper language code for what is spoken; "" lets Whisper detect it.
    static var dictationLanguage: String {
        get { defaults.string(forKey: "dictation_language") ?? "en" }
        set { defaults.set(newValue, forKey: "dictation_language") }
    }

    /// Language name every dictation is translated into; "" keeps the spoken language.
    static var outputLanguage: String {
        get { defaults.string(forKey: "output_language") ?? "" }
        set { defaults.set(newValue, forKey: "output_language") }
    }

    /// Saying "translate this to Spanish" at the start or end of a dictation translates it.
    static var translateCommandEnabled: Bool {
        get { defaults.object(forKey: "translate_command_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "translate_command_enabled") }
    }

    static var voiceMacros: [VoiceMacro] {
        get {
            guard let data = defaults.data(forKey: "voice_macros"),
                  let macros = try? JSONDecoder().decode([VoiceMacro].self, from: data) else { return [] }
            return macros
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "voice_macros") }
    }

    /// When the keyboard last ran with Full Access; lets the app confirm setup.
    static var keyboardLastSeenWithFullAccess: Date? {
        get { defaults.object(forKey: "keyboard_last_seen_full_access") as? Date }
        set { defaults.set(newValue, forKey: "keyboard_last_seen_full_access") }
    }
}

/// Languages offered for dictation and translation (FreeFlow's list).
enum Languages {
    static let all: [(code: String, name: String)] = [
        ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
        ("it", "Italian"), ("pt", "Portuguese"), ("nl", "Dutch"), ("ru", "Russian"),
        ("ja", "Japanese"), ("ko", "Korean"), ("zh", "Chinese"), ("ar", "Arabic"),
        ("hi", "Hindi"), ("tr", "Turkish"), ("pl", "Polish"), ("uk", "Ukrainian"),
        ("sv", "Swedish"), ("no", "Norwegian"), ("da", "Danish"), ("fi", "Finnish"),
        ("cs", "Czech"), ("el", "Greek"), ("he", "Hebrew"), ("vi", "Vietnamese"),
        ("th", "Thai"), ("id", "Indonesian"), ("ro", "Romanian"), ("hu", "Hungarian"),
        ("ca", "Catalan"),
    ]

    /// Alternative names, and languages that can be translated into but not picked for dictation.
    private static let aliases = [
        "mandarin": "Chinese", "cantonese": "Cantonese", "castilian": "Spanish",
        "farsi": "Persian", "persian": "Persian", "tagalog": "Tagalog", "filipino": "Tagalog",
        "bengali": "Bengali", "urdu": "Urdu", "malay": "Malay", "swahili": "Swahili",
        "bulgarian": "Bulgarian", "croatian": "Croatian", "serbian": "Serbian",
        "slovak": "Slovak", "latin": "Latin", "irish": "Irish", "welsh": "Welsh",
    ]

    static func name(forCode code: String) -> String? {
        all.first { $0.code == code }?.name
    }

    /// The display name of a spoken language name, or nil when it is not a language.
    static func name(spoken: String) -> String? {
        let key = spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = all.first(where: { $0.name.lowercased() == key }) { return match.name }
        return aliases[key]
    }
}
