import Foundation

/// Claude Code's OAuth access token, read from its keychain item. Never log or persist `accessToken`.
struct ClaudeToken {
    let accessToken: String
    let expiresAt: Date
}

/// Reads Claude Code's sign-in from the keychain. Thread-safe.
///
/// Vaani never refreshes the OAuth token itself and never writes the keychain. When the token is near
/// expiry it runs headless Claude Code once, which refreshes its own token (under its own lock) as a
/// side effect of making an API call.
final class TokenProvider {
    static let shared = TokenProvider()

    private let lock = NSLock()
    private var refreshRunning = false
    private var lastRefreshStart: Date?

    private static let refreshMinInterval: TimeInterval = 120
    private static let forcedRefreshMinInterval: TimeInterval = 10 * 60
    private static let refreshTimeout: TimeInterval = 60
    private static let keychainTimeout: TimeInterval = 5

    private init() {}

    /// Reads and parses the keychain item. Returns nil if missing or unparseable, or if `security` hangs
    /// (a keychain prompt can block it indefinitely).
    func read() -> ClaudeToken? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do {
            try p.run()
        } catch {
            Log.info("token: could not launch security: \(error.localizedDescription)")
            return nil
        }
        // Wait for exit before reading: the output is a few KB (well under the pipe buffer), so the child
        // can't block on a full pipe, and a keychain prompt can't hold the caller forever.
        guard exited.wait(timeout: .now() + Self.keychainTimeout) != .timedOut else {
            Log.info("token: keychain read timed out")
            p.terminate()
            return nil
        }
        var data = out.fileHandleForReading.readDataToEndOfFile()
        defer { data.resetBytes(in: 0..<data.count) }
        guard p.terminationStatus == 0 else {
            Log.info("token: no Claude Code credentials in keychain (security exit \(p.terminationStatus))")
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty,
              let expMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue
        else {
            Log.info("token: Claude Code credentials could not be parsed")
            return nil
        }
        return ClaudeToken(accessToken: token, expiresAt: Date(timeIntervalSince1970: expMs / 1000))
    }

    /// The current token if it has more than 30 s left. Starts a background refresh when under 290 s.
    func validToken() -> ClaudeToken? {
        guard let t = read() else { return nil }
        let left = t.expiresAt.timeIntervalSinceNow
        if left < 290 { refreshInBackground() }
        if left > 30 { return t }
        Log.info("token: expired or about to expire (\(Int(left)) s left)")
        return nil
    }

    /// Runs `claude -p` once in the background so Claude Code refreshes its own token.
    /// At most one run at a time; at most once per 120 s, or per 10 min when `force`.
    func refreshInBackground(force: Bool = false) {
        lock.lock()
        if refreshRunning {
            lock.unlock()
            return
        }
        // Forced runs are throttled too, just more loosely: a lasting HTTP 401/403 would otherwise start
        // headless claude about once a minute forever.
        let minInterval = force ? Self.forcedRefreshMinInterval : Self.refreshMinInterval
        if let last = lastRefreshStart, Date().timeIntervalSince(last) < minInterval {
            lock.unlock()
            return
        }
        guard let claude = Self.claudePath() else {
            lock.unlock()
            Log.info("token refresh: claude CLI not found")
            return
        }
        refreshRunning = true
        lastRefreshStart = Date()
        lock.unlock()

        DispatchQueue.global(qos: .utility).async {
            self.runRefresh(claude: claude)
            self.lock.lock()
            self.refreshRunning = false
            self.lock.unlock()
        }
    }

    private static func claudePath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func runRefresh(claude: String) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("vaani-refresh-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = ["-p", "Reply with OK.", "--model", "haiku", "--no-session-persistence",
                       "--setting-sources", "local", "--strict-mcp-config", "--disable-slash-commands"]
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/usr/bin:/bin:/opt/homebrew/bin"
        // Make sure the child uses the keychain sign-in (the thing we want refreshed), not an API key or
        // a token inherited from a parent Claude Code session.
        for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDECODE",
                    "CLAUDE_CODE_ENTRYPOINT"] {
            env.removeValue(forKey: key)
        }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        let started = Date()
        Log.info("token refresh: starting headless claude")
        do {
            try p.run()
        } catch {
            Log.info("token refresh: launch failed: \(error.localizedDescription)")
            return
        }
        if exited.wait(timeout: .now() + Self.refreshTimeout) == .timedOut {
            Log.info("token refresh: timed out after \(Int(Self.refreshTimeout)) s, terminating")
            p.terminate()
            if exited.wait(timeout: .now() + 5) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 5)
            }
        }
        let secs = String(format: "%.1f", Date().timeIntervalSince(started))
        if p.isRunning {
            Log.info("token refresh: claude still running after kill (\(secs) s)")
        } else {
            Log.info("token refresh: claude exited with status \(p.terminationStatus) after \(secs) s")
        }
    }
}
