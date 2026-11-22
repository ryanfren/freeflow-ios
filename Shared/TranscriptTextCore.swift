import Foundation

// Ported from FreeFlow for macOS (MIT, github.com/zachlatta/freeflow):
// Sources/TranscriptTextCore.swift and the transcript-command parsing in AppState.swift.

enum TranscriptionResponseParsingError: Error, Equatable {
    case invalidResponse
}

enum TranscriptionResponseParser {
    // Whisper can emit these stock phrases for silence or background noise.
    // Only suppress them when segment metadata independently reports a high
    // probability of no speech, which protects genuine short dictations.
    private static let hallucinationPhrases: Set<String> = [
        "thank you",
        "thank you for watching",
        "thank you very much",
        "thank you so much",
        "thanks for watching",
        "please subscribe",
        "like and subscribe",
        "subtitles by",
        "subtitles by the amara.org community",
        "you"
    ]

    private static let hallucinationNoSpeechThreshold = 0.1

    static func parse(_ data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw TranscriptionResponseParsingError.invalidResponse
        }
        return isHallucination(text: text, json: json) ? "" : text
    }

    private static func isHallucination(text: String, json: [String: Any]) -> Bool {
        let normalized = text
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        guard hallucinationPhrases.contains(normalized),
              let segments = json["segments"] as? [[String: Any]],
              let noSpeechProb = segments.first?["no_speech_prob"] as? Double else {
            return false
        }
        return noSpeechProb >= hallucinationNoSpeechThreshold
    }
}

enum TranscriptOutputSanitizer {
    static func postProcessedTranscript(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return "" }

        if result.hasPrefix("\"") && result.hasSuffix("\"") && result.count > 1 {
            result.removeFirst()
            result.removeLast()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return result == "EMPTY" ? "" : result
    }

    static func commandModeTranscript(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects a cleanup model that answered or carried out the dictation instead of
    /// cleaning it (for example writing the email the speaker only mentioned).
    static func appearsToHaveExecutedInstruction(rawTranscript: String, cleanedTranscript: String) -> Bool {
        let rawTokens = significantTokens(in: rawTranscript)
        let cleanedTokens = significantTokens(in: cleanedTranscript)
        guard !rawTokens.isEmpty, !cleanedTokens.isEmpty else { return false }

        let instructionMarkers: Set<String> = [
            "ask", "answer", "compose", "create", "draft", "email", "generate", "make",
            "message", "prompt", "reply", "respond", "response", "summarize", "tell",
            "translate", "write", "claude", "chatgpt", "ai", "llm"
        ]
        let rawMarkers = rawTokens.intersection(instructionMarkers)
        guard !rawMarkers.isEmpty else { return false }

        let preservedMarkers = rawMarkers.intersection(cleanedTokens)
        let overlap = rawTokens.intersection(cleanedTokens)
        let overlapRatio = Double(overlap.count) / Double(max(rawTokens.count, 1))
        let assistantPreamblePattern = #"(?i)^\s*(sure|certainly|absolutely|here(?:'s| is)|i(?:'d| would) be happy to|i can)\b"#
        let cleanedHasAssistantPreamble = cleanedTranscript.range(of: assistantPreamblePattern, options: .regularExpression) != nil
        let rawHasSamePreamble = rawTranscript.range(of: assistantPreamblePattern, options: .regularExpression) != nil

        return (cleanedHasAssistantPreamble && !rawHasSamePreamble)
            || (preservedMarkers.isEmpty && overlapRatio < 0.35)
    }

    private static func significantTokens(in text: String) -> Set<String> {
        let stopWords: Set<String> = [
            "a", "an", "and", "are", "as", "at", "be", "but", "by", "can", "could",
            "for", "from", "had", "has", "have", "he", "her", "him", "his", "i", "if",
            "in", "into", "is", "it", "its", "just", "me", "my", "of", "on", "or", "our",
            "please", "she", "so", "that", "the", "their", "them", "then", "there", "this",
            "to", "um", "uh", "was", "we", "were", "what", "when", "where", "who", "with",
            "would", "you", "your"
        ]
        let parts = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        return Set(parts.map(String.init).filter { $0.count > 1 && !stopWords.contains($0) })
    }
}

enum TranscriptCommands {
    private static let trailingPressEnterPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[ \t\r\n,;:\-]+)press[ \t\r\n]+enter[\s\p{P}]*$"#
    )

    /// Strips a trailing spoken "press enter" and reports whether it was there.
    static func parsePressEnter(_ transcript: String, enabled: Bool) -> (text: String, pressEnter: Bool) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled else { return (trimmed, false) }
        let range = NSRange(transcript.startIndex..<transcript.endIndex, in: transcript)
        guard let match = trailingPressEnterPattern.firstMatch(in: transcript, range: range),
              let commandRange = Range(match.range, in: transcript) else {
            return (trimmed, false)
        }
        var stripped = transcript
        stripped.removeSubrange(commandRange)
        return (stripped.trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    private static let trailingTranslatePattern = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[\s,;:.!?\-]+)(?:and\s+)?(?:then\s+)?(?:please\s+)?translate\s+(?:(?:this|that|it|all\s+of\s+(?:this|that)|everything|the\s+above)\s+)?(?:in)?to\s+(\p{L}+(?:\s\p{L}+)?)[\s\p{P}]*$"#
    )
    private static let leadingTranslatePattern = try! NSRegularExpression(
        pattern: #"(?i)^\s*(?:please\s+)?translate\s+(?:(?:this|that|it|the\s+following)\s+)?(?:in)?to\s+(\p{L}+)\s*[,:;.\-]*\s+(?=\S)"#
    )

    /// Recognises "translate this to Spanish" spoken at the start or end of a dictation.
    /// Returns the remaining text and the target language, or nil when the phrase is
    /// absent, names no known language, or is the whole dictation (then it is just text).
    static func parseTranslate(_ transcript: String) -> (text: String, language: String)? {
        let range = NSRange(transcript.startIndex..<transcript.endIndex, in: transcript)
        for pattern in [trailingTranslatePattern, leadingTranslatePattern] {
            guard let match = pattern.firstMatch(in: transcript, range: range),
                  let commandRange = Range(match.range, in: transcript),
                  let nameRange = Range(match.range(at: 1), in: transcript) else { continue }
            let spoken = String(transcript[nameRange])
            var language = Languages.name(spoken: spoken)
            if language == nil, let first = spoken.split(separator: " ").first, spoken.lowercased().hasSuffix(" please") {
                language = Languages.name(spoken: String(first))
            }
            guard let language else { continue }
            var remaining = transcript
            remaining.removeSubrange(commandRange)
            remaining = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !remaining.isEmpty else { return nil }
            return (remaining, language)
        }
        return nil
    }

    /// Lowercased, punctuation-free form used to compare speech with a macro's command.
    static func normalizeForMacro(_ text: String) -> String {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }

    static func matchingMacro(for transcript: String, in macros: [VoiceMacro]) -> VoiceMacro? {
        let spoken = normalizeForMacro(transcript)
        guard !spoken.isEmpty else { return nil }
        return macros.first { normalizeForMacro($0.command) == spoken }
    }
}

enum InsertionText {
    /// Adapts dictated text to what already precedes the cursor: a leading space after a
    /// word or sentence, and a trailing space after sentence-ending punctuation.
    static func prepared(_ text: String, textBeforeCursor: String?) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        if let before = textBeforeCursor?.last,
           !before.isWhitespace, !before.isNewline,
           !"([{\"'“‘/@#-_".contains(before),
           let first = result.first, !first.isWhitespace, !".,;:!?)]}".contains(first) {
            result = " " + result
        }
        if let last = result.last, ".!?".contains(last) {
            result += " "
        }
        return result
    }
}
