import Foundation

enum EngineChoice: String, CaseIterable {
    case auto, claude, apple
    var title: String {
        switch self {
        case .auto: return "Claude, fall back to on-device"
        case .claude: return "Claude only"
        case .apple: return "On-device only (Apple, offline)"
        }
    }
}

/// Keep a Claude connection open in the background so dictation starts instantly (~1.2 s faster).
enum KeepWarm: String, CaseIterable {
    case always, recent, off
    var title: String {
        switch self {
        case .always: return "Always (instant start)"
        case .recent: return "For 15 minutes after use"
        case .off: return "Off (connect when you dictate)"
        }
    }
}

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    var engine: EngineChoice {
        get { EngineChoice(rawValue: d.string(forKey: "engine") ?? "") ?? .auto }
        set { d.set(newValue.rawValue, forKey: "engine") }
    }
    /// Hold-to-talk: press Return after pasting.
    var enterAfterHold: Bool {
        get { d.object(forKey: "enterAfterHold") as? Bool ?? true }
        set { d.set(newValue, forKey: "enterAfterHold") }
    }
    var keepWarm: KeepWarm {
        get { KeepWarm(rawValue: d.string(forKey: "keepWarm") ?? "") ?? .always }
        set { d.set(newValue.rawValue, forKey: "keepWarm") }
    }
    /// Language code sent to Claude ("en") and mapped to a locale for Apple ("en" -> "en-US").
    var language: String { d.string(forKey: "language") ?? "en" }
    /// Extra words to bias Claude's recognizer: `defaults write com.vaani.dictation keyterms -array Foo Bar`
    var keyterms: [String] { d.stringArray(forKey: "keyterms") ?? [] }
}
