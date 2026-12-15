import Foundation

/// Appends to ~/Library/Logs/Vaani.log. Never log tokens. Avoid logging dictated text except in test mode.
/// Stays small: at launch and then once a day, only the newest 200 lines are kept.
enum Log {
    static var echo = false
    static let keepLines = 200
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Vaani.log")
    }()
    private static let queue = DispatchQueue(label: "vaani.log")
    private static let fmt = ISO8601DateFormatter()
    /// When to trim next. Only touched on `queue`.
    private static var nextTrim = Date.distantPast

    static func info(_ message: String) {
        let line = "\(fmt.string(from: Date())) \(message)\n"
        let data = Data(line.utf8)
        if echo { FileHandle.standardError.write(data) }
        queue.async {
            if Date() >= nextTrim {
                trim(url, keep: keepLines)
                nextTrim = Date().addingTimeInterval(24 * 60 * 60)
            }
            // The throwing calls: the old seekToEndOfFile()/write(_:) raise an exception on a full disk and crash the app.
            if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Keeps only the last `keep` lines of the file at `url`. Does nothing if it's already that short.
    static func trim(_ url: URL, keep: Int) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        let newline = UInt8(ascii: "\n")
        var lines = data.split(separator: newline, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }   // the file ends with a newline
        guard lines.count > keep else { return }
        var kept = Data(lines.suffix(keep).joined(separator: [newline]))
        kept.append(newline)
        try? kept.write(to: url, options: .atomic)
    }
}
