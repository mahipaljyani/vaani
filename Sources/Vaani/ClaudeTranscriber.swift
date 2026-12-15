import Foundation

/// Streams 16 kHz mono Int16 PCM to Claude Code's voice_stream WebSocket and reports the transcript.
/// Everything (calls, URLSession delegate callbacks, timers) runs on the main thread.
final class ClaudeTranscriber: NSObject, Transcriber, URLSessionWebSocketDelegate {
    let name = "Claude"
    var onUpdate: ((_ committed: String, _ interim: String) -> Void)?
    var onFailure: ((_ message: String) -> Void)?

    private let token: String
    private let language: String
    private let keyterms: [String]

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var opened = false
    /// Completed, failed or cancelled. Nothing is reported after this.
    private var done = false
    private var pending: [Data] = []
    private var committed: [String] = []
    private var interim = ""

    private var keepAliveTimer: Timer?
    private var noDataTimer: Timer?
    private var safetyTimer: Timer?
    private var connectTimer: Timer?

    private var finishing = false
    private var closeStreamSent = false
    private var completion: ((String) -> Void)?
    private var finishStartedAt: Date?
    private var loggedTypes = Set<String>()

    /// Connected and still usable (not finished, failed or cancelled).
    var isOpen: Bool { opened && !done }
    /// Not finished, failed or cancelled (may still be connecting).
    var isAlive: Bool { !done }
    /// Received at least one non-empty transcript.
    private(set) var heardText = false
    /// The server sent something after CloseStream (a transcript, an endpoint or a stream end).
    private var repliedAfterClose = false
    /// finish() ended without the server ever answering CloseStream: a stalled network, not silence.
    private(set) var finishedUnanswered = false
    /// When the socket opened (for recycling idle standby connections).
    private(set) var openedAt: Date?

    private static let keepAliveInterval: TimeInterval = 8

    /// Claude is the only engine (nothing to fall back to), so a slow network gets time instead of an error:
    /// longer waits to connect and to finish. On a normal network nothing changes: replies arrive in well under
    /// a second, long before any of these waits matter.
    var patient = false {
        didSet {
            // A standby connection that is still opening was started with the short watchdog: give it the long one.
            if patient != oldValue, task != nil, !opened, !done { armConnectWatchdog() }
        }
    }
    private var connectTimeout: TimeInterval { patient ? 20 : 6 }
    /// After CloseStream, how long to wait for the first reply before using the text so far.
    private var noDataTimeout: TimeInterval { patient ? 6 : 1.5 }
    /// After finish(), the most to wait for the final text.
    private var safetyTimeout: TimeInterval { patient ? 15 : 5 }

    init(token: String, language: String, keyterms: [String]) {
        self.token = token
        self.language = language
        self.keyterms = keyterms
        super.init()
    }

    // MARK: - Transcriber

    func start() {
        guard task == nil, !done else { return }
        guard let url = makeURL() else {
            fail("Claude speech: bad voice stream URL")
            return
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("claude-cli/2.1.347 (external, cli)", forHTTPHeaderField: "User-Agent")
        request.setValue("cli", forHTTPHeaderField: "x-app")

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        // A dictation can include long silences with no server messages; don't let URLSession time out the socket.
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: OperationQueue.main)
        let task = session.webSocketTask(with: request)
        self.session = session
        self.task = task
        Log.info("claude: connecting to \(url.host ?? "?")\(url.path) (language=\(language), keyterms=\(keyterms.count))")
        task.resume()
        receiveNext()
        armConnectWatchdog()
    }

    /// If the handshake hangs (captive portal, dead network), fail so the app can fall back on-device
    /// (or, when Claude is the only engine, give up only after a long wait).
    private func armConnectWatchdog() {
        connectTimer?.invalidate()
        connectTimer = Timer.scheduledTimer(withTimeInterval: connectTimeout, repeats: false) { [weak self] _ in
            guard let self, !self.opened, !self.done else { return }
            self.fail("Couldn't connect to Claude's voice service (timed out)")
        }
    }

    func feed(_ pcm: Data) {
        guard !done, !finishing, !pcm.isEmpty else { return }
        if opened {
            sendAudio(pcm)
        } else {
            pending.append(pcm)
        }
    }

    func finish(_ completion: @escaping (String) -> Void) {
        guard !done, !finishing else { return }
        finishing = true
        self.completion = completion
        finishStartedAt = Date()
        Log.info("claude: finish requested (open=\(opened), queued chunks=\(pending.count))")
        safetyTimer = Timer.scheduledTimer(withTimeInterval: safetyTimeout, repeats: false) { [weak self] _ in
            self?.safetyTimerFired()
        }
        if opened { sendCloseStream() }
        // Otherwise didOpen flushes the queue and sends CloseStream.
    }

    func cancel() {
        guard !done else { return }
        Log.info("claude: cancelled")
        done = true
        onUpdate = nil
        onFailure = nil
        completion = nil
        teardown()
    }

    // MARK: - URL

    private func makeURL() -> URL? {
        var base = ProcessInfo.processInfo.environment["VOICE_STREAM_BASE_URL"] ?? "wss://api.anthropic.com"
        if base.isEmpty { base = "wss://api.anthropic.com" }
        while base.hasSuffix("/") { base.removeLast() }
        guard var comps = URLComponents(string: base + "/api/ws/speech_to_text/voice_stream") else { return nil }
        var items = [
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "endpointing_ms", value: "300"),
            URLQueryItem(name: "utterance_end_ms", value: "1000"),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "use_conversation_engine", value: "true"),
            URLQueryItem(name: "stt_provider", value: "deepgram-nova3"),
        ]
        for term in keyterms where !term.isEmpty {
            items.append(URLQueryItem(name: "keyterms", value: term))
        }
        comps.queryItems = items
        // URLComponents leaves "+" alone, which a server may read as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return comps.url
    }

    // MARK: - Sending

    private func sendText(_ text: String) {
        task?.send(.string(text)) { error in
            if let error { Log.info("claude: send text failed: \(error.localizedDescription)") }
        }
    }

    private func sendAudio(_ pcm: Data) {
        task?.send(.data(pcm)) { error in
            if let error { Log.info("claude: send audio failed: \(error.localizedDescription)") }
        }
    }

    private func sendCloseStream() {
        guard !closeStreamSent, opened, !done else { return }
        closeStreamSent = true
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
        Log.info("claude: sending CloseStream")
        sendText(#"{"type":"CloseStream"}"#)
        noDataTimer = Timer.scheduledTimer(withTimeInterval: noDataTimeout, repeats: false) { [weak self] _ in
            self?.resolve("no_data_timeout")
        }
    }

    // MARK: - Receiving

    private func receiveNext() {
        guard let task, !done else { return }
        task.receive { [weak self] result in
            let handle = { [weak self] in
                guard let self, !self.done, self.task === task else { return }
                switch result {
                case .success(let message):
                    self.handle(message)
                    self.receiveNext()
                case .failure(let error):
                    self.socketEnded(error: error, closeCode: nil)
                }
            }
            if Thread.isMainThread { handle() } else { DispatchQueue.main.async(execute: handle) }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        if closeStreamSent { repliedAfterClose = true }
        let data: Data
        switch message {
        case .string(let s): data = Data(s.utf8)
        case .data(let d): data = d
        @unknown default: return
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            Log.info("claude: ignored non-JSON frame (\(data.count) bytes)")
            return
        }
        let type = obj["type"] as? String ?? "<none>"
        if type != "TranscriptText" || !loggedTypes.contains(type) {
            // Log each message type, but only the first TranscriptText (they arrive many times a second).
            Log.info("claude: message \(type)")
            loggedTypes.insert(type)
        }

        switch type {
        case "TranscriptText":
            if let text = obj["data"] as? String { gotInterim(text) }
        case "TranscriptInterim":
            if let text = obj["data"] as? String {
                gotInterim(text)
            } else {
                Log.info("claude: TranscriptInterim without string data, keys \(obj.keys.sorted())")
            }
        case "TranscriptEndpoint":
            promoteInterim()
            emit()
            if closeStreamSent { resolve("post_closestream_endpoint") }
        case "TranscriptError":
            let desc = obj["description"] as? String ?? "unknown transcription error"
            let code = obj["error_code"].map { " [\($0)]" } ?? ""
            serverError("Claude speech error: \(desc)\(code)")
        case "error":
            let msg = obj["message"] as? String ?? "unknown error"
            serverError("Claude speech error: \(msg)")
        default:
            Log.info("claude: unknown message type \(type), keys \(obj.keys.sorted())")
        }
    }

    private func gotInterim(_ text: String) {
        if closeStreamSent, noDataTimer != nil {
            noDataTimer?.invalidate()
            noDataTimer = nil
        }
        interim = text
        if !text.isEmpty { heardText = true }
        if Log.echo { Log.info("claude: interim \"\(text)\"") }
        emit()
    }

    private func serverError(_ message: String) {
        Log.info("claude: \(message)")
        if finishing {
            resolve("server_error")
        } else {
            fail(message)
        }
    }

    // MARK: - Transcript state

    private func promoteInterim() {
        let t = interim.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            committed.append(t)
            if Log.echo { Log.info("claude: committed \"\(t)\"") }
        }
        interim = ""
    }

    private var committedText: String {
        committed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private var fullText: String {
        (committed + [interim])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func emit() {
        guard !done else { return }
        onUpdate?(committedText, interim)
    }

    // MARK: - Ending

    private func safetyTimerFired() {
        guard !done else { return }
        if !opened {
            fail("Couldn't connect to Claude speech in time")
        } else {
            resolve("safety_timeout")
        }
    }

    /// Socket closed or errored, from the receive loop or a delegate callback.
    private func socketEnded(error: Error?, closeCode: Int?) {
        guard !done else { return }
        let status = (task?.response as? HTTPURLResponse)?.statusCode
        var detail = ""
        if let closeCode { detail += " code \(closeCode)" }
        if let error { detail += " (\(error.localizedDescription))" }
        Log.info("claude: socket ended\(detail), opened=\(opened), finishing=\(finishing), http=\(status.map(String.init) ?? "-")")

        if !opened {
            if let status, status == 401 || status == 403 {
                TokenProvider.shared.refreshInBackground(force: true)
            }
            if let status, status != 101 {
                fail("Claude speech connection rejected (HTTP \(status))")
            } else {
                fail("Couldn't connect to Claude speech\(error.map { ": \($0.localizedDescription)" } ?? "")")
            }
        } else if finishing {
            resolve("socket_closed")
        } else {
            fail("Claude speech connection closed unexpectedly\(closeCode.map { " (code \($0))" } ?? "")")
        }
    }

    private func resolve(_ reason: String) {
        finishedUnanswered = closeStreamSent && !repliedAfterClose
        guard !done, finishing else { return }
        done = true
        promoteInterim()
        let text = fullText
        let ms = finishStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        Log.info("claude: finalize resolved via \(reason) after \(ms) ms (\(text.count) chars)")
        let cb = completion
        completion = nil
        onUpdate = nil
        onFailure = nil
        teardown()
        cb?(text)
    }

    private func fail(_ message: String) {
        guard !done else { return }
        done = true
        Log.info("claude: failure: \(message)")
        let cb = onFailure
        onFailure = nil
        onUpdate = nil
        completion = nil
        teardown()
        cb?(message)
    }

    private func teardown() {
        keepAliveTimer?.invalidate(); keepAliveTimer = nil
        noDataTimer?.invalidate(); noDataTimer = nil
        safetyTimer?.invalidate(); safetyTimer = nil
        connectTimer?.invalidate(); connectTimer = nil
        pending.removeAll()
        let task = self.task
        let session = self.session
        self.task = nil
        self.session = nil
        task?.cancel(with: .normalClosure, reason: nil)
        // Let the close frame go out, then make sure the session (which retains us) is released.
        session?.finishTasksAndInvalidate()
        if let session {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { session.invalidateAndCancel() }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        guard !done, webSocketTask === task else { return }
        opened = true
        openedAt = Date()
        connectTimer?.invalidate(); connectTimer = nil
        Log.info("claude: connected")
        sendText(#"{"type":"KeepAlive"}"#)
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: Self.keepAliveInterval, repeats: true) { [weak self] _ in
            guard let self, !self.done, !self.closeStreamSent else { return }
            self.sendText(#"{"type":"KeepAlive"}"#)
        }
        let queued = pending
        pending.removeAll()
        if !queued.isEmpty { Log.info("claude: flushing \(queued.count) queued audio chunks") }
        for chunk in queued { sendAudio(chunk) }
        if finishing { sendCloseStream() }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard !done, webSocketTask === task else { return }
        socketEnded(error: nil, closeCode: closeCode.rawValue)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !done, task === self.task else { return }
        socketEnded(error: error, closeCode: nil)
    }
}
