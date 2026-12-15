import Foundation

/// Appends to ~/Library/Logs/Vaani.log. Never log tokens. Avoid logging dictated text except in test mode.
enum Log {
    static var echo = false
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Vaani.log")
    }()
    private static let queue = DispatchQueue(label: "vaani.log")
    private static let fmt = ISO8601DateFormatter()

    static func info(_ message: String) {
        let line = "\(fmt.string(from: Date())) \(message)\n"
        let data = Data(line.utf8)
        if echo { FileHandle.standardError.write(data) }
        queue.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }
}
