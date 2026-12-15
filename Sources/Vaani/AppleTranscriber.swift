import AVFoundation
import Foundation
import Speech

/// Apple's speech recognizer, on-device only so audio never reaches Apple's servers; languages without
/// on-device recognition are refused at start(). Every method and callback runs on the main thread.
final class AppleTranscriber: Transcriber {
    let name = "On-device"
    var onUpdate: ((_ committed: String, _ interim: String) -> Void)?
    var onFailure: ((_ message: String) -> Void)?

    /// What feed() hands the recognizer: Float32, 16 kHz, mono.
    static let audioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private static let finishTimeout: TimeInterval = 3

    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// Bumped whenever a task is replaced or abandoned, so callbacks from older tasks are ignored.
    private var taskID = 0
    private var taskStartedAt = Date()
    /// Text from earlier tasks in this dictation (Apple can end a task on a long pause)...
    private var prefix = ""
    /// ...and the current task's latest (cumulative) text.
    private var current = ""
    private var lastSent = ""
    /// Audio fed before start().
    private var early: [AVAudioPCMBuffer] = []
    private var started = false
    private var finishing = false
    /// Failed, completed or cancelled: no more onUpdate / onFailure.
    private var over = false
    private var cancelled = false
    private var completion: ((String) -> Void)?
    private var timeout: DispatchWorkItem?

    /// "en" maps to en-US; anything else is used as a locale identifier.
    init(language: String) {
        recognizer = Self.makeRecognizer(language: language)
        recognizer?.queue = .main
        recognizer?.defaultTaskHint = .dictation
    }

    deinit { task?.cancel() }

    /// Calls back on main with whether speech recognition is allowed. Asks only if the user hasn't decided yet.
    static func authorize(_ cb: @escaping (Bool) -> Void) {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard status == .notDetermined else {
            DispatchQueue.main.async { cb(status == .authorized) }
            return
        }
        SFSpeechRecognizer.requestAuthorization { newStatus in
            DispatchQueue.main.async { cb(newStatus == .authorized) }
        }
    }

    static func makeRecognizer(language: String) -> SFSpeechRecognizer? {
        let identifier = language == "en" ? "en-US" : language
        if let recognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier)) { return recognizer }
        // A bare code like "hi" may not be a supported locale: use one that speaks it, preferring this Mac's region.
        if let code = Locale(identifier: identifier).language.languageCode {
            let matches = SFSpeechRecognizer.supportedLocales()
                .filter { $0.language.languageCode == code }
                .sorted { $0.identifier < $1.identifier }
            let pick = matches.first { $0.region == Locale.current.region } ?? matches.first
            if let pick, let recognizer = SFSpeechRecognizer(locale: pick) { return recognizer }
        }
        return SFSpeechRecognizer()
    }

    /// The language's name in this Mac's language, e.g. "Hindi", to match how System Settings lists it.
    private static func languageName(_ locale: Locale) -> String {
        guard let code = locale.language.languageCode,
              let name = Locale.current.localizedString(forLanguageCode: code.identifier)
        else { return locale.identifier }
        return name
    }

    // MARK: - Transcriber

    func start() {
        guard !started, !over, !finishing else { return }
        started = true
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            failSoon("Speech recognition isn't allowed. Turn on Vaani in System Settings > Privacy & Security > Speech Recognition.")
            return
        }
        guard let recognizer else {
            failSoon("Apple speech recognition doesn't support this language.")
            return
        }
        guard recognizer.isAvailable else {
            failSoon("Apple speech recognition isn't available right now.")
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            failSoon("On-device speech isn't available for \(Self.languageName(recognizer.locale)). Download it in System Settings › Keyboard › Dictation, or choose Claude in the menu.")
            return
        }
        Log.info("apple: start \(recognizer.locale.identifier), on-device")
        beginTask()
        let queued = early
        early.removeAll()
        for buffer in queued { request?.append(buffer) }
    }

    /// 16 kHz mono Int16 LE PCM. Audio fed before start() is held until start().
    func feed(_ pcm: Data) {
        guard !over, !finishing, let buffer = Self.pcmBuffer(from: pcm) else { return }
        if let request {
            request.append(buffer)
        } else if !started {
            early.append(buffer)
        }
    }

    func finish(_ completion: @escaping (String) -> Void) {
        guard !cancelled, !finishing else { return }
        finishing = true
        self.completion = completion
        early.removeAll()
        guard !over, let request else {
            // Nothing is listening (never started, failed, or stalled): hand back what we have.
            DispatchQueue.main.async { self.complete() }
            return
        }
        request.endAudio()
        let timeout = DispatchWorkItem {
            Log.info("apple: no final result within \(Int(Self.finishTimeout)) s; using the last text")
            self.complete()
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.finishTimeout, execute: timeout)
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        over = true
        completion = nil
        timeout?.cancel()
        timeout = nil
        early.removeAll()
        abandonTask()
    }

    // MARK: - Recognition

    private var fullText: String {
        let tail = current.trimmingCharacters(in: .whitespaces)
        if prefix.isEmpty { return tail }
        if tail.isEmpty { return prefix }
        return prefix + " " + tail
    }

    private func beginTask() {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        // Always required: without it Apple silently uses its servers for languages it won't run on-device.
        request.requiresOnDeviceRecognition = true
        let terms = Settings.shared.keyterms
        if !terms.isEmpty { request.contextualStrings = terms }
        taskID += 1
        let id = taskID
        current = ""
        taskStartedAt = Date()
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            if Thread.isMainThread {
                self?.handle(result, error, id)
            } else {
                DispatchQueue.main.async { self?.handle(result, error, id) }
            }
        }
    }

    private func handle(_ result: SFSpeechRecognitionResult?, _ error: Error?, _ id: Int) {
        guard id == taskID, !over else { return }
        if let result {
            let text = result.bestTranscription.formattedString
            // Partial results are cumulative for the task. Don't let an empty final wipe the last partial.
            if !text.isEmpty || !result.isFinal { current = text }
            sendUpdate()
            guard id == taskID, !over else { return } // onUpdate may have cancelled us
            if result.isFinal {
                taskEnded(nil)
                return
            }
        }
        if let error { taskEnded(error) }
    }

    private func sendUpdate() {
        let text = fullText
        guard text != lastSent else { return }
        lastSent = text
        onUpdate?(text, "")
    }

    /// The current task is over, through a final result or an error.
    private func taskEnded(_ error: Error?) {
        // After finish(), this is the end: an error here (often "no speech detected") still means use the last text.
        if finishing {
            complete()
            return
        }
        let text = fullText
        if text.isEmpty, let error {
            fail(error.localizedDescription)
            return
        }
        // Before finish(), Apple can end a task on a long pause. Keep the text so far as a prefix and carry on.
        let madeProgress = !current.isEmpty || Date().timeIntervalSince(taskStartedAt) >= 2
        prefix = text
        current = ""
        if madeProgress {
            Log.info("apple: task ended mid-dictation (\(Self.describe(error))); continuing in a new task")
            beginTask()
        } else {
            // A fresh task died at once with nothing new: don't spin. finish() returns the text so far.
            Log.info("apple: task ended again right away (\(Self.describe(error))); not restarting")
            abandonTask()
            if text.isEmpty { fail("Apple speech recognition stopped unexpectedly.") }
        }
    }

    private func complete() {
        guard let completion else { return }
        self.completion = nil
        timeout?.cancel()
        timeout = nil
        over = true
        let text = fullText
        abandonTask()
        Log.info("apple: finished, \(text.count) chars")
        completion(text)
    }

    private func fail(_ message: String) {
        guard !over else { return }
        over = true
        early.removeAll()
        abandonTask()
        Log.info("apple: failed: \(message)")
        onFailure?(message)
    }

    /// Lets start() return before the failure is reported.
    private func failSoon(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.fail(message) }
    }

    private func abandonTask() {
        taskID += 1
        task?.cancel()
        task = nil
        request = nil
    }

    private static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "final result" }
        return "\(error.domain) \(error.code)"
    }

    /// 16 kHz mono Int16 little-endian PCM to a Float32 buffer in -1...1. A trailing odd byte is ignored.
    static func pcmBuffer(from pcm: Data) -> AVAudioPCMBuffer? {
        let frames = pcm.count / 2
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0]
        else { return nil }
        pcm.withUnsafeBytes { raw in
            for i in 0..<frames {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                out[i] = Float(sample) / 32_768
            }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }
}
