import AppKit

/// Runs one dictation at a time: hotkey → mic → engine (Claude, or Apple on-device) → paste (or copy).
///
/// Ctrl+Option:
/// - tap (released within 0.35 s): keeps listening; tap again to stop and paste for review.
/// - hold: listens while held; release pastes and (by default) presses Return.
/// - Without "Paste for Me", both copy the text instead and never press Return.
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
    private var engineRequested = false    // the press turned out to be a dictation: the engine was asked to start
    private var retriedClaude = false      // Claude only: reconnected once and resent the recording
    private var stopApp: pid_t?            // the app in front when you stopped; the text goes there or nowhere
    private var engineAttachedAt = Date()

    /// Mic RMS above this counts as speech (about -34 dBFS).
    private static let speechLevel: Float = 0.02
    /// Claude has heard speech this long and returned nothing: treat the connection as dead.
    private static let silentEngineTimeout: TimeInterval = 3.5

    private static let holdThreshold: TimeInterval = 0.35
    /// A tap keeps listening until the second tap; stop by itself after this long.
    private static let maxDuration: TimeInterval = 10 * 60

    // MARK: hotkey events

    func comboDown() {
        if !active { begin() }
    }

    /// `interrupted`: another key, Shift/Cmd, a click or a scroll came with Ctrl+Option (a shortcut).
    func comboUp(heldFor: TimeInterval, interrupted: Bool) {
        guard active, model.phase == .listening else { return }
        switch mode {
        case .pending:
            guard !interrupted else { return }
            if heldFor >= Self.holdThreshold {
                mode = .hold
                model.mode = .hold
                confirm(session)
                finish(pressEnter: model.enterOnRelease)
            } else {
                mode = .toggle
                model.mode = .toggle
                holdItem?.cancel()
                confirm(session)
                showNow()
            }
        case .toggle:
            // A shortcut pressed while dictating isn't the second tap.
            guard !interrupted else { return }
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
        engineRequested = false
        retriedClaude = false
        stopApp = nil
        transcriber = nil
        model.phase = .listening
        model.mode = .pending
        model.committed = ""
        model.interim = ""
        model.level = 0
        model.error = nil
        model.succeeded = false
        model.sentWithReturn = false
        model.copied = false
        model.pastes = Settings.shared.autoPaste && TextInserter.allowed
        model.enterOnRelease = model.pastes && Settings.shared.enterAfterHold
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

        // Once held past the threshold, it's push-to-talk: say so in the pill, and start the engine.
        let hold = DispatchWorkItem { [weak self] in
            guard let self, self.session == s, self.active, self.mode == .pending else { return }
            self.model.mode = .hold
            self.confirm(s)
        }
        holdItem = hold
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold, execute: hold)

        // A tap that's never tapped again (you walked away) stops by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxDuration) { [weak self] in
            guard let self, self.session == s, self.active, self.model.phase == .listening else { return }
            Log.info("dictation reached \(Int(Self.maxDuration / 60)) minutes; stopping")
            self.confirm(s)
            self.finish(pressEnter: false)
        }
        // The engine (and the network) waits until the press is known to be a dictation: a tap, or held past the
        // threshold. A Ctrl+Option shortcut is cancelled before any audio leaves the Mac; what the mic heard in the
        // meantime is buffered and replayed into the engine.
    }

    /// The press is a dictation, not a shortcut: start the engine (once).
    private func confirm(_ s: Int) {
        guard session == s, active, !engineRequested else { return }
        engineRequested = true
        startEngine(s)
    }

    private func startEngine(_ s: Int) {
        switch Settings.shared.engine {
        case .apple:
            startApple(s)
        case .claude, .auto:
            connectClaude(s)
        }
    }

    private func connectClaude(_ s: Int) {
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
        if retryClaude(s, message) { return }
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
        stopApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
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
        // Longer than the transcriber's own final wait (5 s, or 15 s when Claude is the only engine).
        armFinishTimeout(pressEnter: pressEnter, s, after: Settings.shared.engine == .claude ? 20 : 10)
    }

    private func armFinishTimeout(pressEnter: Bool, _ s: Int, after limit: TimeInterval) {
        finishTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.session == s, self.active else { return }
            Log.info("finish timed out; using the text so far")
            self.complete(self.currentText, pressEnter: pressEnter, s)
        }
        finishTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: timeout)
    }

    /// Claude only (nothing to fall back to): the connection dropped or never answered. Open a fresh one, once,
    /// and resend everything heard so far; it finishes right away if you've already stopped.
    private func retryClaude(_ s: Int, _ reason: String) -> Bool {
        guard Settings.shared.engine == .claude, !retriedClaude, session == s, active else { return false }
        retriedClaude = true
        Log.info("claude: \(reason); reconnecting and resending the recording")
        transcriber?.cancel()
        transcriber = nil
        if let pressEnter = finishRequested { armFinishTimeout(pressEnter: pressEnter, s, after: 30) }
        connectClaude(s)
        return true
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
                if self.retryClaude(s, "no reply after the recording ended") { return }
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
        // You switched apps while it was finishing: never type (or press Return) somewhere else. Leave it on the
        // clipboard instead and say so.
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let moved = stopApp != nil && front != stopApp
        if moved { Log.info("focus moved to another app while finishing; copied instead of pasting") }
        let pasted = !moved && Settings.shared.autoPaste && TextInserter.canPaste(into: front)
        if pasted {
            TextInserter.insertWhenKeysReleased(clean, pressEnter: pressEnter)
        } else {
            TextInserter.copy(clean)
        }
        showSuccess(clean, pasted: pasted, sent: pasted && pressEnter)
    }

    /// Recent Dictations: paste it where you're typing, or copy it and say so.
    func reuse(_ text: String) {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if Settings.shared.autoPaste, TextInserter.canPaste(into: front) {
            TextInserter.insertWhenKeysReleased(text, pressEnter: false)
            return
        }
        TextInserter.copy(text)
        guard !active else { return }
        session += 1
        model.error = nil
        showSuccess(text, pasted: false, sent: false)
        showNow()
    }

    /// Brief success state (check mark), then hide. A new dictation in between takes over.
    private func showSuccess(_ text: String, pasted: Bool, sent: Bool) {
        let s = session
        model.committed = text
        model.interim = ""
        model.sentWithReturn = sent
        model.copied = !pasted
        model.succeeded = true
        model.phase = .idle
        DispatchQueue.main.asyncAfter(deadline: .now() + (pasted ? 0.55 : 2.2)) { [weak self] in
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

    /// Engine failure: paste (or copy) whatever was heard, without Return, then show the error.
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
