import AppKit
import Network

/// Keeps one Claude voice connection open and idle (with KeepAlive) so dictation starts instantly.
/// Opening a connection takes ~1.2 s (measured), which used to delay the first words of every dictation.
///
/// A standby is used for at most one dictation; a fresh one is opened right after it's taken.
/// Standbys are recycled every few minutes, after the Mac wakes, and when the network changes,
/// because a silently dead socket can't be detected (the server doesn't answer WebSocket pings reliably).
final class ClaudeStandby {
    static let shared = ClaudeStandby()

    private var standby: ClaudeTranscriber?
    private var retryDelay: TimeInterval = 2
    private var retryItem: DispatchWorkItem?
    private var recycleTimer: Timer?
    private var lastUsed = Date()
    private var connecting = false
    private let pathMonitor = NWPathMonitor()
    private var lastPathKey: String?

    /// Recycle an idle standby after this long.
    private static let maxIdle: TimeInterval = 4 * 60

    private init() {}

    /// Call once at launch (main thread).
    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Log.info("standby: Mac woke up; reconnecting")
            self?.recycle(after: 2)
        }
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.drop()
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            // Gateways too, sorted so a reordered list isn't mistaken for a change: another Wi-Fi network
            // keeps the interface names but leaves the old connection half-dead.
            let key = "\(path.status)-" + path.availableInterfaces.map { $0.name }.joined(separator: ",")
                + "-" + path.gateways.map { $0.debugDescription }.sorted().joined(separator: ",")
            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.lastPathKey = key }
                guard let previous = self.lastPathKey, previous != key else { return }
                Log.info("standby: network changed; reconnecting")
                self.recycle(after: path.status == .satisfied ? 1 : 5)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "vaani.path"))
        recycleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.recycleIfStale()
        }
        warm()
    }

    private var wanted: Bool {
        let settings = Settings.shared
        guard settings.engine != .apple else { return false }
        switch settings.keepWarm {
        case .always: return true
        case .recent: return Date().timeIntervalSince(lastUsed) < 15 * 60
        case .off: return false
        }
    }

    /// Makes sure a standby connection exists or is being opened (main thread).
    func warm() {
        guard wanted else { drop(); return }
        if let s = standby, s.isAlive { return }
        guard !connecting else { return }
        connecting = true
        retryItem?.cancel()
        DispatchQueue.global(qos: .utility).async {
            let token = TokenProvider.shared.validToken()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.connecting = false
                guard self.wanted, self.standby?.isAlive != true else { return }
                guard let token else {
                    Log.info("standby: no valid sign-in yet; retrying later")
                    self.scheduleRetry()
                    return
                }
                let settings = Settings.shared
                let t = ClaudeTranscriber(token: token.accessToken, language: settings.language, keyterms: settings.keyterms)
                t.onFailure = { [weak self, weak t] message in
                    guard let self, let t, self.standby === t else { return }
                    Log.info("standby: connection lost (\(message))")
                    self.standby = nil
                    self.scheduleRetry()
                }
                self.standby = t
                t.start()
            }
        }
    }

    /// Hands over the standby connection (open, or still opening) for a dictation, and opens the next one.
    func take() -> ClaudeTranscriber? {
        lastUsed = Date()
        defer { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.warm() } }
        guard let t = standby, t.isAlive else { standby = nil; return nil }
        standby = nil
        t.onFailure = nil
        retryDelay = 2
        Log.info("standby: taken (\(t.isOpen ? "open" : "still connecting"))")
        return t
    }

    /// Settings changed (engine or keep-warm mode).
    func settingsChanged() {
        if wanted { warm() } else { drop() }
    }

    /// My Words changed: they're sent when connecting, so the idle connection has to be replaced.
    func wordsChanged() { recycle(after: 0) }

    private func drop() {
        retryItem?.cancel()
        standby?.cancel()
        standby = nil
    }

    private func recycle(after delay: TimeInterval) {
        drop()
        retryDelay = 2
        let item = DispatchWorkItem { [weak self] in self?.warm() }
        retryItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func recycleIfStale() {
        guard wanted else { drop(); return }
        if let s = standby, let opened = s.openedAt, Date().timeIntervalSince(opened) > Self.maxIdle {
            recycle(after: 0)
        } else if standby == nil, !connecting, retryItem == nil {
            warm()
        }
    }

    private func scheduleRetry() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        retryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.retryItem = nil
            self?.warm()
        }
        retryItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
