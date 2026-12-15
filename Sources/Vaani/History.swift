import Foundation

/// The last 25 dictations, newest first, for the menu's Recent Dictations. Kept in this Mac's user defaults only
/// (never in the log). Main thread.
enum History {
    static let limit = 25
    private static let key = "recentDictations"

    static var items: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func add(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var list = items.filter { $0 != text }   // saying the same thing again moves it to the top
        list.insert(text, at: 0)
        UserDefaults.standard.set(Array(list.prefix(limit)), forKey: key)
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }

    /// One line of at most `max` characters, for a menu item.
    static func title(_ text: String, max: Int = 60) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard line.count > max else { return line }
        return String(line.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }
}
