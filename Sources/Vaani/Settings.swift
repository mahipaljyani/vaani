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
    /// Press ⌘V for you. Needs a permission, so it's off until you turn it on (menu: Paste for Me).
    var autoPaste: Bool {
        get { d.bool(forKey: "autoPaste") }
        set { d.set(newValue, forKey: "autoPaste") }
    }
    /// Vaani 1.0 always pasted. Whoever had already allowed that keeps it; everyone else starts with it off.
    func chooseAutoPasteOnce(alreadyAllowed: Bool) {
        if d.object(forKey: "autoPaste") == nil { autoPaste = alreadyAllowed }
    }
    /// Hold-to-talk: press Return after pasting. Only when Vaani does the pasting.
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
    /// Names and terms to listen for (menu: My Words). Sent to Claude when connecting, and given to Apple's recognizer.
    var keyterms: [String] {
        get { d.stringArray(forKey: "keyterms") ?? [] }
        set { d.set(newValue, forKey: "keyterms") }
    }

    /// Words typed one per line (or separated by commas): trimmed, no repeats, at most 100 short ones,
    /// because they all travel in the connection's URL.
    static func words(from text: String) -> [String] {
        var seen = Set<String>()
        let words = text.split { $0.isNewline || $0 == "," }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.count <= 50 && seen.insert($0.lowercased()).inserted }
        return Array(words.prefix(100))
    }
}
