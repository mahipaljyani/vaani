import Foundation
import Combine

/// A speech-to-text engine. Every method and every callback runs on the main thread.
protocol Transcriber: AnyObject {
    /// Shown in the pill's chip: "Claude" or "On-device".
    var name: String { get }
    /// Live text. `committed` = finished phrases, `interim` = the phrase still being heard.
    var onUpdate: ((_ committed: String, _ interim: String) -> Void)? { get set }
    /// Fatal error. Never called after cancel(), or after finish's completion has run.
    var onFailure: ((_ message: String) -> Void)? { get set }
    func start()
    /// 16 kHz, mono, signed 16-bit little-endian PCM. May be called before the engine is connected: buffer it.
    func feed(_ pcm: Data)
    /// No more audio is coming. Calls `completion` exactly once with the full final text (may be empty).
    func finish(_ completion: @escaping (String) -> Void)
    /// Stop now. No callbacks after this.
    func cancel()
}

/// State the pill UI renders. Mutated only on the main thread by DictationController.
final class DictationModel: ObservableObject {
    enum Phase { case idle, listening, finishing }
    /// pending = key just pressed (tap or hold not known yet), toggle = tapped, hold = being held.
    enum Mode { case pending, toggle, hold }
    @Published var phase: Phase = .idle
    @Published var mode: Mode = .pending
    @Published var committed = ""
    @Published var interim = ""
    /// Linear RMS of the latest mic buffer (0...1, speech is usually 0.01...0.3).
    /// Mic level, updated ~20 times a second. Not @Published: the pill reads it on each frame, so level
    /// changes don't trigger extra redraws between frames.
    var level: Float = 0
    /// "Claude" or "On-device".
    @Published var engine = "Claude"
    /// When set, the pill shows this error instead of the transcript.
    @Published var error: String?
    /// Whether releasing a hold will press Return (pill says "release to send" vs "release to insert").
    @Published var enterOnRelease = true
    /// Whether Vaani pastes the text itself. If not, it's copied (pill says "release to copy").
    @Published var pastes = true
    /// Set right after the text was pasted or copied; the pill shows a brief success state (~0.5 s), then hides.
    @Published var succeeded = false
    /// With `succeeded`: true if Return was pressed too ("Sent"), false if only pasted ("Inserted").
    @Published var sentWithReturn = false
    /// With `succeeded`: the text was copied, not pasted (Paste for Me is off or not allowed, or you switched apps
    /// while it was finishing).
    @Published var copied = false
}
