import AppKit

/// Runs one dictation at a time: hotkey → mic → engine (Claude, or Apple on-device) → paste.
///
/// Ctrl+Option:
/// - tap (released within 0.35 s): keeps listening; tap again to stop and paste for review.
/// - hold: listens while held; release pastes and (by default) presses Return.
/// - Esc cancels. Ctrl+Option+another key is treated as a shortcut and cancels silently.
final class DictationController {
    let model = DictationModel()
    var isActive: Bool { active }
    /// A dictation started or ended (main thread). Esc is swallowed only while one is active.
    var onActiveChange: ((Bool) -> Void)?

    private lazy var panel = PillPanel(model: model)
    private let audio = AudioCapture()
    private var transcriber: Transcriber?
    private var buffered: [Data] = []      // whole dictation, replayed into the fallback engine
    private var active = false {
        didSet { if active != oldValue { onActiveChange?(active) } }
    }
    private var mode: DictationModel.Mode = .pending
    private var session = 0                // bumps per dictation; stale callbacks compare against it
    private var finishRequested: Bool?     // pressEnter, once the user has stopped
    private var audioDone = false
    private var fellBack = false
    private var showItem: DispatchWorkItem?
    private var holdItem: DispatchWorkItem?
    private var finishTimeout: DispatchWorkItem?
    private var firstSpeechAt: Date?       // first mic buffer loud enough to be speech
    private var engineAttachedAt = Date()

    /// Mic RMS above this counts as speech (about -34 dBFS).
    private static let speechLevel: Float = 0.02
    /// Claude has heard speech this long and returned nothing: treat the connection as dead.
    private static let silentEngineTimeout: TimeInterval = 3.5

    private static let holdThreshold: TimeInterval = 0.35

    // MARK: hotkey events

    func comboDown() {
        if !active { begin() }
    }

    func comboUp(heldFor: TimeInterval) {
        guard active, model.phase == .listening else { return }
        switch mode {
        case .pending:
            if heldFor >= Self.holdThreshold {
                mode = .hold
                model.mode = .hold
                finish(pressEnter: Settings.shared.enterAfterHold)
            } else {
                mode = .toggle
                model.mode = .toggle
                holdItem?.cancel()
                showNow()
            }
        case .toggle:
            finish(pressEnter: false)
        case .hold:
            break
        }
    }

    func comboInterrupted() {
        if active && mode == .pending { cancel() }
    }

    /// Esc while dictating: cancel.
    func escape() {
        guard active else { return }
        cancel()
    }

    // MARK: lifecycle

    private func begin() {
        session += 1
        let s = session
        active = true
        mode = .pending
        buffered = []
        finishRequested = nil
        audioDone = false
        fellBack = false
        firstSpeechAt = nil
        transcriber = nil
        model.phase = .listening
        model.mode = .pending
        model.committed = ""
        model.interim = ""
        model.level = 0
        model.error = nil
        model.succeeded = false
        model.sentWithReturn = false
        model.enterOnRelease = Settings.shared.enterAfterHold
        model.engine = Settings.shared.engine == .apple ? "On-device" : "Claude"

        audio.onChunk = { [weak self] data in self?.handleAudio(data, s) }
        audio.onLevel = { [weak self] level in
            guard let self, self.session == s else { return }
            self.model.level = level
            if level > Self.speechLevel, self.firstSpeechAt == nil { self.firstSpeechAt = Date() }
        }
        audio.onFailure = { [weak self] error in
            guard let self, self.session == s, self.active else { return }
            Log.info("audio start failed: \(error.localizedDescription)")
            self.showError("Microphone isn't available. Allow it in System Settings → Privacy → Microphone.")
        }
        // Starts on the audio queue; the main thread doesn't wait for the microphone.
        audio.start()

        // Show the pill after a beat, so Ctrl+Option+key shortcuts don't flash it.
        let show = DispatchWorkItem { [weak self] in
            guard let self, self.session == s, self.active else { return }
            self.showNow()
        }
        showItem = show
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: show)

        // Once held past the threshold, it's push-to-talk: say so in the pill.
        let hold = DispatchWorkItem { [weak self] in
            guard let self, self.session == s, self.active, self.mode == .pending else { return }
            self.model.mode = .hold
        }
        holdItem = hold
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold, execute: hold)

        startEngine(s)
    }

    private func startEngine(_ s: Int) {
        switch Settings.shared.engine {
        case .apple:
            startApple(s)
        case .claude, .auto:
            // Instant start: use the connection that's already open in the background.
            if let warm = ClaudeStandby.shared.take() {
                startClaude(s, transcriber: warm)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let token = TokenProvider.shared.validToken()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session == s, self.active else { return }
                    if let token {
                        let settings = Settings.shared
                        self.startClaude(s, transcriber: ClaudeTranscriber(
                            token: token.accessToken, language: settings.language, keyterms: settings.keyterms))
                    } else {
                        self.claudeFailed(s, "Claude sign-in isn't available (open Claude Code once)")
                    }
                }
            }
        }
    }

    private func startClaude(_ s: Int, transcriber t: ClaudeTranscriber) {
        // Claude only: nothing to fall back to, so let a slow network catch up instead of giving up.
        t.patient = Settings.shared.engine == .claude
        wire(t, s)
        t.onFailure = { [weak self] message in
            guard let self, self.session == s else { return }
            self.claudeFailed(s, message)
        }
        attach(t, s, engineName: "Claude")
    }

    private func claudeFailed(_ s: Int, _ message: String) {
        Log.info("claude failed: \(message)")
        transcriber?.cancel()
        transcriber = nil
        if Settings.shared.engine == .auto && !fellBack {
            fellBack = true
            startApple(s)
        } else {
            fail("Claude: \(message)")
        }
    }

    private func startApple(_ s: Int) {
        model.engine = "On-device"
        AppleTranscriber.authorize { [weak self] ok in
            guard let self, self.session == s, self.active else { return }
            guard ok else {
                self.fail("Allow Speech Recognition for Vaani in System Settings → Privacy")
                return
            }
            let t = AppleTranscriber(language: Settings.shared.language)
            self.wire(t, s)
            t.onFailure = { [weak self] message in
                guard let self, self.session == s else { return }
                self.fail(message)
            }
            self.attach(t, s, engineName: "On-device")
        }
    }

    private func wire(_ t: Transcriber, _ s: Int) {
        t.onUpdate = { [weak self] committed, interim in
            guard let self, self.session == s, self.active else { return }
            self.model.committed = committed
            self.model.interim = interim
        }
    }

    /// Starts an engine, replays everything heard so far, and finishes it right away if the user already stopped.
    private func attach(_ t: Transcriber, _ s: Int, engineName: String) {
        transcriber = t
        model.engine = engineName
        engineAttachedAt = Date()
        t.start()
        guard session == s, active, transcriber === t else { return }   // start() may have failed synchronously
        for chunk in buffered { t.feed(chunk) }
        if let pressEnter = finishRequested, audioDone {
            finishEngine(t, pressEnter: pressEnter, s)
        }
    }

    private func handleAudio(_ data: Data, _ s: Int) {
        guard session == s, active else { return }
        buffered.append(data)
        transcriber?.feed(data)

        // Safety net: an open Claude connection that hears speech but never answers is dead. Switch engines.
        // Only when there is one to switch to: with Claude as the only engine, keep listening (the network may be slow).
        if Settings.shared.engine == .auto,
           let claude = transcriber as? ClaudeTranscriber, claude.isOpen, !claude.heardText,
           let spoke = firstSpeechAt,
           Date().timeIntervalSince(spoke) > Self.silentEngineTimeout,
           Date().timeIntervalSince(engineAttachedAt) > Self.silentEngineTimeout {
            claudeFailed(s, "no transcript came back")
        }
    }

    private func finish(pressEnter: Bool) {
        guard active, model.phase == .listening else { return }
        let s = session
        model.phase = .finishing
        finishRequested = pressEnter
        showItem?.cancel()
        holdItem?.cancel()
        showNow()
        audio.stop { [weak self] in
            guard let self, self.session == s, self.active else { return }
            self.audioDone = true
            if let t = self.transcriber { self.finishEngine(t, pressEnter: pressEnter, s) }
            // No engine yet: attach() finishes it once one is ready.
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.session == s, self.active else { return }
            Log.info("finish timed out; using the text so far")
            self.complete(self.currentText, pressEnter: pressEnter, s)
        }
        finishTimeout = timeout
        // Longer than the transcriber's own final wait (5 s, or 15 s when Claude is the only engine).
        let limit: TimeInterval = Settings.shared.engine == .claude ? 20 : 10
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: timeout)
    }

    private func finishEngine(_ t: Transcriber, pressEnter: Bool, _ s: Int) {
        t.finish { [weak self] text in
            guard let self, self.session == s, self.transcriber === t else { return }
            // Claude returned nothing although there was speech: let the on-device engine try the recording.
            let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if blank, t is ClaudeTranscriber, self.firstSpeechAt != nil,
               Settings.shared.engine == .auto, !self.fellBack {
                self.claudeFailed(s, "empty transcript")
                return
            }
            // Nothing came back at all, even after waiting: say so instead of quietly closing the pill.
            if blank, let claude = t as? ClaudeTranscriber, claude.finishedUnanswered {
                Log.info("claude: no reply after the recording ended")
                self.showError("Claude didn't answer in time. Check your connection and try again.")
                return
            }
            self.complete(text, pressEnter: pressEnter, s)
        }
    }

    private func complete(_ text: String, pressEnter: Bool, _ s: Int) {
        guard session == s, active else { return }
        active = false
        finishTimeout?.cancel()
        transcriber = nil
        buffered = []
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Log.info("dictation done: \(clean.count) chars, return=\(pressEnter)")
        guard !clean.isEmpty else {
            model.phase = .idle
            panel.dismiss()
            return
        }
        History.add(clean)
        TextInserter.insertWhenKeysReleased(clean, pressEnter: pressEnter)

        // Brief success state (check mark), then hide. A new dictation in between takes over.
        model.committed = clean
        model.interim = ""
        model.sentWithReturn = pressEnter
        model.succeeded = true
        model.phase = .idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            guard let self, self.session == s, !self.active else { return }
            self.panel.dismiss()
        }
    }

    private func cancel() {
        session += 1
        active = false
        showItem?.cancel()
        holdItem?.cancel()
        finishTimeout?.cancel()
        audio.stop(nil)
        transcriber?.cancel()
        transcriber = nil
        buffered = []
        model.phase = .idle
        panel.dismiss()
        Log.info("dictation cancelled")
    }

    /// Engine failure: paste whatever was heard (without Return), then show the error.
    private func fail(_ message: String) {
        let text = currentText
        if active, !text.isEmpty { complete(text, pressEnter: false, session) }
        showError(message)
    }

    private func showError(_ message: String) {
        Log.info("error shown: \(message)")
        session += 1
        let s = session
        active = false
        showItem?.cancel()
        holdItem?.cancel()
        finishTimeout?.cancel()
        audio.stop(nil)
        transcriber?.cancel()
        transcriber = nil
        buffered = []
        model.succeeded = false
        model.error = message
        model.phase = .idle
        showNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.session == s else { return }
            self.panel.dismiss()
        }
    }

    private func showNow() { panel.present() }

    private var currentText: String {
        [model.committed, model.interim]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
