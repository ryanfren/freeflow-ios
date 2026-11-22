import Foundation

// Ported from FreeFlow for macOS (MIT): Sources/LLMCooldownManager.swift.

/// Remembers which models Groq has rate-limited and until when, so a request that is
/// certain to be rejected is not sent. Stored in the App Group so the app and keyboard agree.
struct ModelCooldowns {
    /// Used when a 429 carries no usable reset time.
    static let defaultSeconds: TimeInterval = 60

    var defaults: UserDefaults = AppGroup.defaults

    private func key(_ model: String) -> String { "llm_cooldown_expiry_\(model)" }

    func isCoolingDown(_ model: String, now: Date = Date()) -> Bool {
        let expiry = defaults.double(forKey: key(model))
        return expiry > 0 && now.timeIntervalSince1970 < expiry
    }

    /// Seconds until the model can be used again; 0 when it is available.
    func remaining(_ model: String, now: Date = Date()) -> TimeInterval {
        max(0, defaults.double(forKey: key(model)) - now.timeIntervalSince1970)
    }

    func set(_ model: String, retryAfter: TimeInterval, now: Date = Date()) {
        defaults.set(now.addingTimeInterval(max(retryAfter, 1)).timeIntervalSince1970, forKey: key(model))
    }

    /// How long Groq says to wait, from a 429 response's headers.
    /// - Parameter bodyHint: a wait time parsed from the error message, used when no header gives one.
    static func retryAfter(from response: HTTPURLResponse, bodyHint: TimeInterval? = nil) -> TimeInterval {
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }
        // No requests left: wait for the request quota (often the daily one) to reset.
        if let remaining = header("x-ratelimit-remaining-requests").flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           remaining <= 0,
           let reset = header("x-ratelimit-reset-requests").flatMap(parseDuration) {
            return reset
        }
        if let value = header("retry-after").flatMap(parseDuration) { return value }
        if let bodyHint { return bodyHint }
        if let value = header("x-ratelimit-reset-tokens").flatMap(parseDuration) { return value }
        return defaultSeconds
    }

    /// Parses plain seconds ("12.5") or Groq's unit form ("2m59.56s", "7.66s", "120ms").
    static func parseDuration(_ value: String) -> TimeInterval? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed) { return seconds.isFinite && seconds >= 0 ? seconds : nil }
        var total: TimeInterval = 0
        var number = ""
        var matchedUnit = false
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let character = trimmed[index]
            if character.isNumber || character == "." {
                number.append(character)
                index = trimmed.index(after: index)
                continue
            }
            guard let amount = Double(number) else { return nil }
            number = ""
            if trimmed[index...].hasPrefix("ms") {
                total += amount / 1000
                index = trimmed.index(index, offsetBy: 2)
            } else if character == "h" {
                total += amount * 3600
                index = trimmed.index(after: index)
            } else if character == "m" {
                total += amount * 60
                index = trimmed.index(after: index)
            } else if character == "s" {
                total += amount
                index = trimmed.index(after: index)
            } else {
                return nil
            }
            matchedUnit = true
        }
        guard number.isEmpty, matchedUnit else { return nil }
        return total.isFinite && total >= 0 ? total : nil
    }
}
