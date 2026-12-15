import AppKit
import SwiftUI

// MARK: - Motion tokens (every animation in the pill uses one of these)

extension Animation {
    /// The pill arriving: ease-out, scale 0.96 -> 1 and an 8 pt rise.
    static let pillEnter = Animation.smooth(duration: 0.28)
    /// The pill leaving: ease-in, scale to 0.98, no bounce.
    static let pillExit = Animation.easeIn(duration: 0.14)
    /// Title, hints and engine chip swapping.
    static let pillSwap = Animation.easeInOut(duration: 0.2)
    /// Words arriving, grey interim settling to white.
    static let pillText = Animation.easeOut(duration: 0.18)
    /// The pill growing from one line to two (iOS sheet "move" curve).
    static let pillResize = Animation.timingCurve(0.32, 0.72, 0, 1, duration: 0.25)
    /// Tone changes: error tint, finishing and success glow.
    static let pillTone = Animation.easeInOut(duration: 0.2)
    /// The success check mark: the one place with a little overshoot.
    static let pillConfirm = Animation.snappy(duration: 0.32, extraBounce: 0.1)
}

// MARK: - Metrics and palette

enum PillMetrics {
    static let pillWidth: CGFloat = 560
    /// The transparent panel is larger than the pill so the glow has room.
    static let panelSize = CGSize(width: 640, height: 170)
    /// Distance from the bottom of the panel to the bottom of the pill (room for the glow).
    static let bottomInset: CGFloat = 34
    static let badgeSize: CGFloat = 50
    static let leadingPad: CGFloat = 14
    static let trailingPad: CGFloat = 22
    static let verticalPad: CGFloat = 14
    static let columnGap: CGFloat = 14
    /// Concentric with the badge: the pill's ends wrap the circle at an even 14 pt.
    static let cornerRadius: CGFloat = verticalPad + badgeSize / 2
    static let textWidth: CGFloat = pillWidth - leadingPad - badgeSize - columnGap - trailingPad
    static let transcriptFontSize: CGFloat = 17
}

enum PillPalette {
    // "Lotus": rose to orchid light on plum-ink glass (matches the Sound Lotus app icon).
    static let accentA = Color(red: 1.00, green: 0.47, blue: 0.67)
    static let accentMid = Color(red: 0.91, green: 0.45, blue: 0.86)
    static let accentB = Color(red: 0.69, green: 0.47, blue: 1.00)
    static let bodyTop = Color(red: 0.084, green: 0.064, blue: 0.106)
    static let bodyBottom = Color(red: 0.045, green: 0.034, blue: 0.060)
    /// The border's colour loop: A -> mid -> B -> back.
    static let flow: [Color] = [accentA, accentMid, accentB, accentMid, accentA]
    static let title = Color(white: 0.80)
    static let hint = Color(white: 0.50)
    static let committed = Color(white: 0.97)
    static let interim = Color(white: 0.54)
    static let placeholder = Color(white: 0.42)
    // Errors stay a warm vermilion so they never read as the rose accent.
    static let errorTint = Color(red: 1.00, green: 0.48, blue: 0.30)
    static let errorText = Color(red: 0.97, green: 0.88, blue: 0.84)
    static let errorDisc = [Color(red: 0.33, green: 0.19, blue: 0.14), Color(red: 0.20, green: 0.13, blue: 0.11)]
    static let errorEdge = [Color(red: 0.93, green: 0.42, blue: 0.27), Color(red: 0.48, green: 0.28, blue: 0.21)]
}

// MARK: - Presentation state (driven by PillPanel)

final class PillPresence: ObservableObject {
    enum Stage { case hidden, shown, leaving }
    @Published var stage: Stage
    init(stage: Stage) { self.stage = stage }
    /// For previews and any host that doesn't animate the pill in and out.
    static let alwaysShown = PillPresence(stage: .shown)
}

/// Pins the pill's clock (seconds) so previews are repeatable. Nil = live.
private struct PillClockKey: EnvironmentKey { static let defaultValue: Double? = nil }
extension EnvironmentValues {
    var pillClock: Double? {
        get { self[PillClockKey.self] }
        set { self[PillClockKey.self] = newValue }
    }
}

/// The parts of DictationModel the pill shows, minus the audio level.
private struct PillSnapshot: Equatable {
    var phase: DictationModel.Phase
    var mode: DictationModel.Mode
    var committed: String
    var interim: String
    var engine: String
    var error: String?
    var enterOnRelease: Bool
    var succeeded: Bool
    var sentWithReturn: Bool

    init(_ m: DictationModel) {
        phase = m.phase
        mode = m.mode
        committed = m.committed
        interim = m.interim
        engine = m.engine
        error = m.error
        enterOnRelease = m.enterOnRelease
        succeeded = m.succeeded
        sentWithReturn = m.sentWithReturn
    }
}

/// A plain idle model means "being dismissed": keep showing the last state while the pill fades out.
private final class SnapshotMemory {
    var last: PillSnapshot?
    func resolve(_ live: PillSnapshot) -> PillSnapshot {
        if live.phase == .idle, live.error == nil, !live.succeeded, let last { return last }
        last = live
        return live
    }
}

private enum PillTone: Equatable {
    case live, finishing, success, error
    init(_ s: PillSnapshot) {
        if s.error != nil { self = .error }
        else if s.succeeded { self = .success }
        else if s.phase == .finishing { self = .finishing }
        else { self = .live }
    }
}

// MARK: - PillView

struct PillView: View {
    @ObservedObject private var model: DictationModel
    @ObservedObject private var presence: PillPresence
    @State private var memory = SnapshotMemory()
    @State private var motionEngine = PillMotionEngine()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillClock) private var clock

    init(model: DictationModel, presence: PillPresence = .alwaysShown) {
        _model = ObservedObject(wrappedValue: model)
        _presence = ObservedObject(wrappedValue: presence)
    }

    var body: some View {
        let snap = memory.resolve(PillSnapshot(model))
        let tone = PillTone(snap)
        let stage = presence.stage
        let active = model.phase != .idle || model.error != nil || model.succeeded
        let running = stage == .shown && active && clock == nil
        let level = model.level
        let calm = reduceMotion
        // One clock for everything that moves continuously.
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !running)) { context in
            let motion = motionEngine.step(time: clock ?? context.date.timeIntervalSinceReferenceDate,
                                           rawLevel: level, tone: tone, reduceMotion: calm)
            PillCard(snap: snap, tone: tone, motion: motion, reduceMotion: calm)
        }
        .scaleEffect(calm ? 1 : Self.scale(stage), anchor: .bottom)
        .offset(y: calm || stage != .hidden ? 0 : 8)
        .padding(.bottom, PillMetrics.bottomInset)
        .frame(width: PillMetrics.panelSize.width, height: PillMetrics.panelSize.height, alignment: .bottom)
    }

    private static func scale(_ stage: PillPresence.Stage) -> CGFloat {
        switch stage {
        case .hidden: return 0.96
        case .shown: return 1
        case .leaving: return 0.98
        }
    }
}

// MARK: - Card

private struct PillCard: View {
    let snap: PillSnapshot
    let tone: PillTone
    let motion: PillMotion
    let reduceMotion: Bool

    private var title: String {
        switch tone {
        case .live: return "Dictating"
        case .finishing: return "Finishing"
        case .success: return snap.sentWithReturn ? "Sent" : "Inserted"
        case .error: return "Couldn\u{2019}t dictate"
        }
    }

    var body: some View {
        // Re-evaluated every frame: the static parts are Equatable, so SwiftUI skips them unless they change.
        let transcript = TranscriptContent(snap: snap, tone: tone)
        HStack(alignment: .center, spacing: PillMetrics.columnGap) {
            WaveBadge(tone: tone, motion: motion, reduceMotion: reduceMotion)
            VStack(alignment: .leading, spacing: 5) {
                PillHeader(title: title, isError: tone == .error, engine: snap.engine,
                           showHints: tone == .live, mode: snap.mode, enterOnRelease: snap.enterOnRelease)
                    .equatable()
                TranscriptView(content: transcript, reduceMotion: reduceMotion)
                    .equatable()
                    .overlay(alignment: .topLeading) {
                        SheenOverlay(content: transcript, position: motion.sheen, reduceMotion: reduceMotion)
                    }
            }
            .frame(width: PillMetrics.textWidth, alignment: .leading)
        }
        .padding(.leading, PillMetrics.leadingPad)
        .padding(.trailing, PillMetrics.trailingPad)
        .padding(.vertical, PillMetrics.verticalPad)
        .frame(width: PillMetrics.pillWidth)
        .background(PillBackground(tone: tone, motion: motion))
        .animation(.pillResize, value: transcript.layoutKey)
    }
}

private struct PillHeader: View, Equatable {
    let title: String
    let isError: Bool
    let engine: String
    let showHints: Bool
    let mode: DictationModel.Mode
    let enterOnRelease: Bool

    private var hintKey: String { showHints ? "\(mode)-\(enterOnRelease)" : "none" }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(isError ? PillPalette.errorTint : PillPalette.title)
                .contentTransition(.opacity)
                .animation(.pillSwap, value: title)
            ZStack(alignment: .leading) {
                EngineChip(name: engine)
                    .id(engine)
                    .transition(.opacity)
            }
            .animation(.pillSwap, value: engine)
            Spacer(minLength: 8)
            ZStack(alignment: .trailing) {
                if showHints {
                    hints
                        .id(hintKey)
                        .transition(.opacity)
                }
            }
            .animation(.pillSwap, value: hintKey)
        }
        .frame(height: 18)
    }

    private var hints: some View {
        HStack(alignment: .center, spacing: 12) {
            switch mode {
            case .pending:
                EmptyView()
            case .toggle:
                HintGroup(key: "\u{2303}\u{2325}", label: "done")
            case .hold:
                Text(enterOnRelease ? "release to send" : "release to insert")
                    .font(.system(size: 12))
                    .foregroundColor(PillPalette.hint)
            }
            HintGroup(key: "esc", label: "cancel")
        }
    }
}

// MARK: - Header pieces

private struct EngineChip: View {
    let name: String

    private var symbol: String {
        let n = name.lowercased()
        if n.contains("device") || n.contains("apple") || n.contains("local") { return "laptopcomputer" }
        if n.contains("claude") { return "sparkle" }
        return "waveform"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [PillPalette.accentA, PillPalette.accentB],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(name)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color(white: 0.74))
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(shape.fill(Color.white.opacity(0.07)))
        .overlay(shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5))
    }
}

private struct HintGroup: View {
    let key: String
    let label: String

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            Keycap(label: key)
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(PillPalette.hint)
        }
    }
}

private struct Keycap: View {
    let label: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Text(label)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundColor(Color(white: 0.76))
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 17)
            .background(
                shape.fill(LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0.07)],
                                          startPoint: .top, endPoint: .bottom))
            )
            .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
            // A darker lip under the key, like a real keycap.
            .background(shape.fill(Color.black.opacity(0.35)).offset(y: 1))
    }
}

// MARK: - Transcript

/// What the transcript row shows. Cheap to rebuild every frame: the fitting is cached.
private struct TranscriptContent: Equatable {
    enum Kind: Equatable { case text, placeholder, error }
    let kind: Kind
    let fitted: FittedText

    @MainActor init(snap: PillSnapshot, tone: PillTone) {
        if let error = snap.error {
            kind = .error
            fitted = TranscriptFitter.error(error.isEmpty ? "Something went wrong." : error)
        } else if let f = TranscriptFitter.fit(committed: snap.committed, interim: snap.interim,
                                               settled: tone == .success) {
            kind = .text
            fitted = f
        } else {
            kind = .placeholder
            fitted = TranscriptFitter.placeholder(tone == .finishing ? "One moment\u{2026}" : "Listening\u{2026}")
        }
    }

    /// Changes when the pill's height may change.
    var layoutKey: String { "\(kind)-\(fitted.lines)" }
}

private enum TranscriptStyle {
    static func apply(_ text: Text, kind: TranscriptContent.Kind) -> some View {
        text
            .font(.system(size: kind == .error ? 15 : PillMetrics.transcriptFontSize, weight: .medium))
            .lineLimit(2)
            .truncationMode(kind == .error ? .tail : .head)
    }
}

private struct TranscriptView: View, Equatable {
    let content: TranscriptContent
    let reduceMotion: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch content.kind {
            case .error:
                TranscriptStyle.apply(Text(content.fitted.base), kind: .error)
                    .transition(.opacity)
            case .text:
                words.transition(.opacity)
            case .placeholder:
                words.transition(.opacity)
            }
        }
        .animation(.pillSwap, value: content.kind)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var words: some View {
        TranscriptStyle.apply(Text(content.fitted.base), kind: content.kind)
            .contentTransition(reduceMotion ? .opacity : .interpolate)
            .animation(.pillText, value: content.fitted.base)
    }
}

/// A soft light passing over the words still being heard. The only per-frame change is the mask's offset.
private struct SheenOverlay: View {
    let content: TranscriptContent
    let position: Double
    let reduceMotion: Bool

    var body: some View {
        if content.kind != .error, let sheenText = content.fitted.sheen, !reduceMotion, position > -0.2, position < 1.2 {
            TranscriptStyle.apply(Text(sheenText), kind: content.kind)
                .opacity(0.5)
                .mask(alignment: .leading) { SheenBand(position: position) }
                .allowsHitTesting(false)
        }
    }
}

private struct SheenBand: View {
    let position: Double
    static let width: CGFloat = 120

    var body: some View {
        let travel = PillMetrics.textWidth + Self.width
        LinearGradient(stops: [.init(color: .clear, location: 0),
                               .init(color: .white, location: 0.5),
                               .init(color: .clear, location: 1)],
                       startPoint: .leading, endPoint: .trailing)
            .frame(width: Self.width)
            .offset(x: -Self.width + CGFloat(position) * travel)
    }
}

private struct FittedText: Equatable {
    var base: AttributedString
    /// The same text with only the still-changing words visible, for the sheen.
    var sheen: AttributedString?
    var lines: Int
}

/// Keeps the transcript to two lines by dropping whole words from the front, so the latest words stay visible.
@MainActor
private enum TranscriptFitter {
    static let maxLines = 2
    static let font = NSFont.systemFont(ofSize: PillMetrics.transcriptFontSize, weight: .medium)
    /// A little narrower than the real column, so SwiftUI never wraps onto a third line.
    static let measureWidth = PillMetrics.textWidth - 8

    private static let storage = NSTextStorage()
    private static let layout: NSLayoutManager = {
        let lm = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: measureWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        lm.addTextContainer(container)
        storage.addLayoutManager(lm)
        return lm
    }()

    private static var cacheKey: [String] = []
    private static var cacheValue: FittedText?

    static func placeholder(_ s: String) -> FittedText {
        FittedText(base: colored(s, PillPalette.placeholder), sheen: colored(s, Color(white: 0.9)), lines: 1)
    }

    static func error(_ s: String) -> FittedText {
        FittedText(base: colored(s, PillPalette.errorText), sheen: nil, lines: min(lineCount(s), maxLines))
    }

    /// Committed text in white, interim in grey, with a leading "…" when words were dropped. Nil when there's no text.
    static func fit(committed: String, interim: String, settled: Bool) -> FittedText? {
        let key = [committed, interim, settled ? "1" : "0"]
        if key == cacheKey { return cacheValue }
        let value = computeFit(committed: committed, interim: interim, settled: settled)
        cacheKey = key
        cacheValue = value
        return value
    }

    private static func computeFit(committed: String, interim: String, settled: Bool) -> FittedText? {
        var c = clean(committed)
        var i = clean(interim)
        if c.isEmpty {
            i = String(i.drop(while: \.isWhitespace))
        } else {
            c = String(c.drop(while: \.isWhitespace))
            if let last = c.last, let first = i.first, !last.isWhitespace, !first.isWhitespace { i = " " + i }
        }
        if c.isEmpty && i.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        if settled { c += i; i = "" }

        let chars = Array(c + i)
        let start = visibleStart(chars)
        let split = c.count
        let tailStart = max(start, split)
        let shownCommitted = start < split ? String(chars[start..<split]) : ""
        let shownInterim = tailStart < chars.count ? String(chars[tailStart...]) : ""
        let dots = start > 0 ? "\u{2026}" : ""

        var base = colored(dots, Color(white: 0.6))
        base += colored(shownCommitted, PillPalette.committed)
        base += colored(shownInterim, PillPalette.interim)

        var sheen: AttributedString?
        if !shownInterim.trimmingCharacters(in: .whitespaces).isEmpty {
            var s = colored(dots + shownCommitted, .clear)
            s += colored(shownInterim, Color(white: 0.95))
            sheen = s
        }
        let lines = min(lineCount(dots + shownCommitted + shownInterim), maxLines)
        return FittedText(base: base, sheen: sheen, lines: lines)
    }

    private static func colored(_ s: String, _ color: Color) -> AttributedString {
        var a = AttributedString(s)
        a.swiftUI.foregroundColor = color
        return a
    }

    private static func clean(_ s: String) -> String {
        String(s.map { $0.isNewline || $0 == "\t" ? " " : $0 })
    }

    /// The first character to show. 0 means everything fits.
    private static func visibleStart(_ chars: [Character]) -> Int {
        if lineCount(String(chars)) <= maxLines { return 0 }
        // Two lines hold far fewer than 400 characters; never look further back.
        let floor = max(1, chars.count - 400)
        let words = (floor..<chars.count).filter { chars[$0 - 1].isWhitespace && !chars[$0].isWhitespace }
        if let k = firstFitting(words, chars) { return k }
        // One enormous "word" (a URL, or a language without spaces): cut anywhere.
        return firstFitting(Array(floor..<chars.count), chars) ?? max(chars.count - 1, 0)
    }

    /// Binary search for the smallest start whose tail fits (fewer lines as more is dropped).
    private static func firstFitting(_ candidates: [Int], _ chars: [Character]) -> Int? {
        guard let lastCandidate = candidates.last, fits(lastCandidate, chars) else { return nil }
        var lo = 0, hi = candidates.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if fits(candidates[mid], chars) { hi = mid } else { lo = mid + 1 }
        }
        return candidates[lo]
    }

    private static func fits(_ start: Int, _ chars: [Character]) -> Bool {
        lineCount("\u{2026}" + String(chars[start...])) <= maxLines
    }

    static func lineCount(_ s: String) -> Int {
        guard !s.isEmpty else { return 1 }
        let lm = layout
        storage.setAttributedString(NSAttributedString(string: s, attributes: [.font: font]))
        let glyphs = lm.numberOfGlyphs
        var lines = 0
        var index = 0
        while index < glyphs {
            var range = NSRange(location: 0, length: 0)
            _ = lm.lineFragmentRect(forGlyphAt: index, effectiveRange: &range)
            lines += 1
            index = max(NSMaxRange(range), index + 1)
            if lines > maxLines { break }
        }
        return max(lines, 1)
    }
}

// MARK: - Continuous motion (one clock, no layout work)

/// Per-frame values for everything that moves continuously.
private struct PillMotion {
    /// Smoothed voice level, 0...1 (drives the glow and the ring).
    var level: Double
    /// Bar heights, 0...1.
    var bars: [Double]
    /// Rotation of the border's colour loop, in degrees.
    var flowAngle: Double
    /// Sheen sweep position across the transcript (0...1 = visible).
    var sheen: Double
    /// Slow breathing for the lotus, -1...1 (0 with Reduce Motion).
    var breath: Double = 0
    /// Lotus rotation in radians, integrated over time so speed changes are smooth.
    var spin: Double = 0
}

/// Linear RMS to 0...1 through dB: -50 dB -> 0, -10 dB -> 1.
private enum PillLevel {
    static func normalized(_ rms: Float) -> Double {
        let r = Double(rms)
        guard r > 0, r.isFinite else { return 0 }
        let db = 20 * log10(r)
        return min(max((db + 50) / 40, 0), 1)
    }
}

private final class PillMotionEngine {
    private var lastTime: Double?
    private var level = 0.0
    private var pos = [Double](repeating: 0, count: BarField.count)
    private var vel = [Double](repeating: 0, count: BarField.count)
    private var spin = 0.0
    private var spinRate = 0.7

    /// Spring for each bar: about 2.9 Hz, damping ratio 0.75 (settles in ~0.25 s, barely overshoots).
    private let stiffness = 330.0
    private let damping = 27.0

    func step(time t: Double, rawLevel: Float, tone: PillTone, reduceMotion: Bool) -> PillMotion {
        let target = tone == .live ? PillLevel.normalized(rawLevel) : 0
        if let last = lastTime {
            let dt = min(max(t - last, 0), 0.1)
            lastTime = t
            // Envelope: quick attack, slower release.
            let tau = target > level ? 0.06 : 0.22
            level += (target - level) * (1 - exp(-dt / tau))
            // Lotus spin: one turn per ~9 s when quiet, up to ~2.7 s while speaking; slows right down when finishing.
            let rateGoal: Double
            switch tone {
            case .live: rateGoal = 0.7 + 1.6 * level
            case .finishing: rateGoal = 0.25
            case .success, .error: rateGoal = 0
            }
            spinRate += (rateGoal - spinRate) * (1 - exp(-dt / 0.35))
            if !reduceMotion { spin = (spin + spinRate * dt).truncatingRemainder(dividingBy: 2 * .pi * 120) }
            let goal = BarField.targets(tone: tone, level: level, time: t, wobble: !reduceMotion)
            var remaining = dt
            while remaining > 1e-6 {
                let h = min(remaining, 1.0 / 240)
                for i in 0..<BarField.count {
                    let a = stiffness * (goal[i] - pos[i]) - damping * vel[i]
                    vel[i] += a * h
                    pos[i] += vel[i] * h
                }
                remaining -= h
            }
        } else {
            lastTime = t
            level = target
            pos = BarField.targets(tone: tone, level: target, time: t, wobble: !reduceMotion)
        }

        let sheenPeriod = 2.6
        let u = (t.truncatingRemainder(dividingBy: sheenPeriod)) / sheenPeriod
        return PillMotion(
            level: level,
            bars: pos.map { min(max($0, 0), 1) },
            flowAngle: reduceMotion ? 200 : (t * 40).truncatingRemainder(dividingBy: 360),
            sheen: reduceMotion ? -1 : u / 0.62, // sweeps for the first 62% of each period, then rests
            breath: reduceMotion ? 0 : sin(t * 2 * .pi / (tone == .finishing ? 3.4 : 2.6)),
            spin: spin
        )
    }
}

private enum BarField {
    static let count = 5
    /// Centre bars move most.
    static let profile: [Double] = [0.56, 0.8, 1.0, 0.8, 0.56]

    static func targets(tone: PillTone, level: Double, time t: Double, wobble: Bool) -> [Double] {
        profile.indices.map { i in
            let d = Double(i)
            let p = profile[i]
            switch tone {
            case .live:
                let fast = wobble ? 0.5 + 0.5 * sin(t * (6.3 + d * 1.27) + d * 2.1) : 0.6
                let slow = wobble ? 0.5 + 0.5 * sin(t * (1.6 + d * 0.37) + d * 1.3) : 0.5
                let rest = (0.18 + 0.18 * slow) * (0.6 + 0.4 * p) // a small waveform even when quiet
                let voice = level * p * (0.72 + 0.28 * fast) // follows the mic
                return min(rest + (1 - rest) * voice, 1)
            case .finishing:
                // A calm wave travelling across the bars.
                let wave = wobble ? 0.5 + 0.5 * sin(t * 3.0 - d * 0.85) : 0.5
                return (0.16 + 0.3 * wave) * (0.6 + 0.4 * p)
            case .success:
                return 0.1 * p
            case .error:
                return [0.08, 0.16, 0.26, 0.16, 0.08][i]
            }
        }
    }
}

// MARK: - Waveform badge

private struct WaveBadge: View {
    let tone: PillTone
    let motion: PillMotion
    let reduceMotion: Bool

    var body: some View {
        let size = PillMetrics.badgeSize
        let L = motion.level
        let isError = tone == .error
        let isSuccess = tone == .success
        let theta = motion.flowAngle * .pi / 180
        let start = UnitPoint(x: 0.5 - 0.5 * cos(theta), y: 0.5 - 0.5 * sin(theta))
        let end = UnitPoint(x: 0.5 + 0.5 * cos(theta), y: 0.5 + 0.5 * sin(theta))

        ZStack {
            // A faint ring that swells with the voice.
            Circle()
                .strokeBorder(LinearGradient(colors: [PillPalette.accentA, PillPalette.accentB], startPoint: start, endPoint: end),
                              lineWidth: 1)
                .scaleEffect(1.12 + 0.1 * L)
                .opacity(isError || isSuccess ? 0 : 0.1 + 0.5 * L)
            // The disc: the brand gradient turns slowly; muted red-grey on error.
            if isError {
                Circle()
                    .fill(LinearGradient(colors: PillPalette.errorDisc, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .transition(.opacity)
            } else {
                Circle()
                    .fill(LinearGradient(colors: [PillPalette.accentA, PillPalette.accentMid, PillPalette.accentB],
                                         startPoint: start, endPoint: end))
                    .transition(.opacity)
            }
            // Inner light that pulses with the voice.
            Circle()
                .fill(RadialGradient(colors: [Color.white.opacity(isError ? 0 : 0.05 + 0.24 * L), Color.white.opacity(0)],
                                     center: .center, startRadius: 0, endRadius: size * 0.5))
            // Glassy sheen from the top left.
            Circle()
                .fill(RadialGradient(colors: [Color.white.opacity(isError ? 0.07 : 0.16), Color.white.opacity(0)],
                                     center: UnitPoint(x: 0.32, y: 0.1), startRadius: 0, endRadius: size * 0.6))
            Circle()
                .strokeBorder(Color.white.opacity(isError ? 0.10 : 0.22), lineWidth: 0.5)

            // The Sound Lotus: petals open with the voice, breathe when quiet, close calmly while finishing.
            LotusMark(open: tone == .live ? min(1, L * 1.25) : 0,
                      breath: motion.breath,
                      spin: motion.spin,
                      color: isError ? PillPalette.errorTint.opacity(0.75) : Color.white.opacity(0.97))
                .frame(width: 40, height: 40)
                .shadow(color: Color.white.opacity(isError ? 0 : 0.25 + 0.35 * L), radius: 2.5 + 3 * L)
                .scaleEffect(isSuccess && !reduceMotion ? 0.55 : 1)
                .opacity(isSuccess ? 0 : 1)

            CheckMark()
                .trim(from: 0, to: isSuccess || reduceMotion ? 1 : 0)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                .frame(width: 19, height: 14)
                .offset(x: -0.5, y: 0.5)
                .scaleEffect(isSuccess || reduceMotion ? 1 : 0.6)
                .opacity(isSuccess ? 1 : 0)
        }
        .animation(isSuccess ? .pillConfirm : nil, value: isSuccess)
        .animation(.pillTone, value: isError)
        .frame(width: size, height: size)
        .shadow(color: PillPalette.accentMid.opacity(isError ? 0 : 0.26 + 0.34 * L), radius: 10, x: 0, y: 2)
    }
}

/// The Sound Lotus standing on a turntable, seen from the front and a little from above. The platform turns
/// (one way, at `spin`), carrying the petals around the stem: front petals bright and full, back petals dimmer and
/// behind the bud, thin when edge-on. Petals open outward with the voice. Drawn in a Canvas (no layout per frame).
private struct LotusMark: View {
    let open: Double
    let breath: Double
    let spin: Double
    let color: Color

    private struct Petal {
        let depth: Double          // -1 back ... 1 front
        let path: Path
    }

    var body: some View {
        Canvas { ctx, size in
            let r = min(size.width, size.height) / 2
            let cx = size.width / 2
            let base = CGPoint(x: cx, y: size.height / 2 + r * 0.36)
            let o = CGFloat(open)
            let b = CGFloat(breath)
            let tilt: CGFloat = 0.30                       // how much we look down on the platform
            let ring = CGSize(width: r * 0.74, height: r * 0.74 * tilt)

            // The platform: a soft ellipse, with dots riding on it so the rotation is always visible.
            let platform = Path(ellipseIn: CGRect(x: cx - ring.width, y: base.y - ring.height,
                                                  width: ring.width * 2, height: ring.height * 2))
            ctx.stroke(platform, with: .color(color.opacity(0.35)), lineWidth: max(1, r * 0.06))
            var frontDots: [(CGPoint, Double)] = []
            for i in 0..<4 {
                let a = spin + Double(i) * .pi / 2 + .pi / 4
                let p = CGPoint(x: cx + ring.width * CGFloat(sin(a)), y: base.y + ring.height * CGFloat(cos(a)))
                let d = cos(a)
                if d < 0 { Self.dot(&ctx, p, r * 0.065, color.opacity(0.35)) } else { frontDots.append((p, d)) }
            }

            // Petals around the stem.
            let count = 6
            let opening = 0.58 + 0.34 * Double(o) + 0.04 * Double(b)   // radians away from vertical
            let length = r * (0.74 + 0.08 * o)
            var petals: [Petal] = []
            for i in 0..<count {
                let theta = spin + Double(i) * 2 * .pi / Double(count)
                let side = sin(opening) * sin(theta)       // left/right on screen
                let depth = sin(opening) * cos(theta)      // toward the viewer
                let up = cos(opening)
                let tip = CGPoint(x: base.x + length * CGFloat(side),
                                  y: base.y - length * CGFloat(up) + length * tilt * CGFloat(depth))
                let facing = abs(cos(theta))               // edge-on petals look thin
                let width = r * 0.34 * CGFloat(0.32 + 0.68 * facing)
                petals.append(Petal(depth: cos(theta), path: Self.leaf(from: base, to: tip, width: width)))
            }
            petals.sort { $0.depth < $1.depth }

            for p in petals where p.depth < 0 {
                ctx.fill(p.path, with: .color(color.opacity(0.38 + 0.3 * (1 + p.depth))))
            }
            // The bud stands in the middle, between the back and front petals.
            let budTip = CGPoint(x: cx, y: base.y - r * (0.92 + 0.06 * o + 0.03 * b))
            ctx.fill(Self.leaf(from: base, to: budTip, width: r * 0.3), with: .color(color))
            for p in petals where p.depth >= 0 {
                ctx.fill(p.path, with: .color(color.opacity(0.72 + 0.28 * p.depth)))
            }
            for (p, d) in frontDots { Self.dot(&ctx, p, r * (0.07 + 0.02 * d), color.opacity(0.6 + 0.4 * d)) }
        }
    }

    /// A pointed leaf from `a` to `b`, bulging `width` to each side.
    private static func leaf(from a: CGPoint, to b: CGPoint, width: CGFloat) -> Path {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = max(sqrt(dx * dx + dy * dy), 0.001)
        let nx = -dy / len * width, ny = dx / len * width
        let mid = CGPoint(x: a.x + dx * 0.5, y: a.y + dy * 0.5)
        var p = Path()
        p.move(to: a)
        p.addQuadCurve(to: b, control: CGPoint(x: mid.x + nx, y: mid.y + ny))
        p.addQuadCurve(to: a, control: CGPoint(x: mid.x - nx, y: mid.y - ny))
        p.closeSubpath()
        return p
    }

    private static func dot(_ ctx: inout GraphicsContext, _ p: CGPoint, _ radius: CGFloat, _ color: Color) {
        ctx.fill(Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)), with: .color(color))
    }
}

/// Five rounded bars, evenly spaced and centred; drawn in a Canvas so per-frame updates do no layout.
private struct Bars: View {
    let heights: [Double]
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let barWidth: CGFloat = 3
            let gap: CGFloat = 3.5
            let n = CGFloat(heights.count)
            let total = n * barWidth + (n - 1) * gap
            var x = (size.width - total) / 2
            for v in heights {
                let h = barWidth + (size.height - barWidth) * CGFloat(v)
                let rect = CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h)
                ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(color))
                x += barWidth + gap
            }
        }
    }
}

private struct CheckMark: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * 0.55))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        return p
    }
}

// MARK: - Background

/// An angular gradient stretched to the pill's shape, so the colours travel evenly around it.
private struct FlowGradient: View {
    let angle: Angle

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let h = max(geo.size.height, 1)
            Rectangle()
                .fill(AngularGradient(colors: PillPalette.flow, center: .center, angle: angle))
                .frame(width: h, height: h)
                .scaleEffect(x: w / h, y: 1)
                .frame(width: w, height: h)
        }
    }
}

private struct PillBackground: View {
    let tone: PillTone
    let motion: PillMotion

    private var glow: Double {
        switch tone {
        case .live: return 0.42 + 0.4 * motion.level
        case .finishing: return 0.34
        case .success: return 0.45
        case .error: return 0
        }
    }

    /// Light spilling below the pill.
    private var underglow: Double {
        switch tone {
        case .live: return 0.12 + 0.3 * motion.level
        case .finishing: return 0.12
        case .success: return 0.18
        case .error: return 0
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PillMetrics.cornerRadius, style: .continuous)
        let L = motion.level
        let isError = tone == .error
        let angle = Angle.degrees(motion.flowAngle)
        let glowPad: CGFloat = 24

        ZStack {
            // Grounding shadow, for light windows behind the pill.
            shape.fill(Color.black.opacity(0.3)).blur(radius: 11).offset(y: 4)
            if isError {
                shape.stroke(LinearGradient(colors: PillPalette.errorEdge, startPoint: .leading, endPoint: .trailing), lineWidth: 6)
                    .blur(radius: 12)
                    .opacity(0.2)
                    .transition(.opacity)
            } else {
                // Light spilling below the pill.
                Capsule()
                    .fill(LinearGradient(colors: [PillPalette.accentA, PillPalette.accentB], startPoint: .leading, endPoint: .trailing))
                    .frame(height: 18)
                    .padding(.horizontal, 70)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .offset(y: 4)
                    .blur(radius: 13)
                    .opacity(underglow)
                    .transition(.opacity)
                // Soft outer glow: flows with the border and breathes with the voice.
                FlowGradient(angle: angle)
                    .padding(-glowPad)
                    .mask { shape.stroke(lineWidth: 8 + 6 * L).padding(glowPad) }
                    .blur(radius: 16)
                    .opacity(glow)
                    .transition(.opacity)
            }
            // Real frosted glass: blur whatever is behind the window, so text behind never bleeds through.
            if !PillRenderMode.preview {
                BehindWindowBlur()
                    .clipShape(shape)
            }
            // Body: very dark glass over the blur.
            shape.fill(LinearGradient(colors: [PillPalette.bodyTop, PillPalette.bodyBottom],
                                      startPoint: .top, endPoint: .bottom))
                .opacity(0.9)
            // Glass: a faint lift on the upper half.
            shape.fill(LinearGradient(colors: [Color.white.opacity(0.045), Color.white.opacity(0)],
                                      startPoint: .top, endPoint: .center))
            // A faint tint of the accent behind the badge.
            shape.fill(RadialGradient(colors: [PillPalette.accentA.opacity(isError ? 0.03 : 0.10), .clear],
                                      center: UnitPoint(x: 0.07, y: 0.5), startRadius: 2, endRadius: 170))
            // Grain, barely there.
            Grain.image.resizable(resizingMode: .tile)
                .opacity(0.035)
                .blendMode(.plusLighter)
                .clipShape(shape)
            // Top inner highlight.
            shape.inset(by: 1)
                .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0)],
                                             startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45)),
                              lineWidth: 0.75)
            // Border: a hairline of light with a little bloom.
            if isError {
                shape.strokeBorder(LinearGradient(colors: PillPalette.errorEdge, startPoint: .leading, endPoint: .trailing),
                                   lineWidth: 1)
                    .opacity(0.75)
                    .transition(.opacity)
            } else {
                FlowGradient(angle: angle)
                    .mask { shape.strokeBorder(lineWidth: 2.5) }
                    .blur(radius: 2)
                    .opacity(0.55)
                    .transition(.opacity)
                FlowGradient(angle: angle)
                    .mask { shape.strokeBorder(lineWidth: 1) }
                    .opacity(0.95)
                    .transition(.opacity)
            }
        }
        .animation(.pillTone, value: tone)
    }
}

/// A small tile of monochrome noise, made once.
@MainActor
private enum Grain {
    static let image: Image = {
        let px = 128
        var bytes = [UInt8](repeating: 0, count: px * px)
        var s: UInt32 = 0x2545F491
        for i in bytes.indices {
            s ^= s << 13; s ^= s >> 17; s ^= s << 5
            bytes[i] = UInt8(truncatingIfNeeded: s >> 24)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: px, height: px, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: px,
                               space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return Image(nsImage: NSImage()) }
        return Image(decorative: cg, scale: 2)
    }()
}


/// NSVisualEffectView that blurs the content behind the (transparent) panel.
private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Set by PreviewRenderer: ImageRenderer can't draw NSVisualEffectView, so previews skip the blur.
enum PillRenderMode {
    static var preview = false
}
