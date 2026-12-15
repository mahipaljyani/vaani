import AppKit

/// Vaani's mark, the "Sound Lotus": a bud, a pair of petals opening like sound arcs, and a ripple below.
/// The same silhouette as the app icon's small sizes (tools/make-icon.swift), as menu-bar template images.
enum BrandIcon {
    static let size = NSSize(width: 18, height: 18)

    /// Monochrome template image for the menu bar (18×18 pt, crisp at @2x), same silhouette as the app icon.
    static func menuBarImage() -> NSImage {
        image(Pose.rest)
    }

    /// While dictating: the same mark animated. The petals open, spread and lift with the voice, and breathe gently
    /// when it's quiet. `phase` is seconds; `level` is linear mic RMS 0...1. Template image too, so it adapts to
    /// light and dark menu bars.
    static func menuBarImage(phase: Double, level: Float) -> NSImage {
        let breath = sin(phase * 2 * .pi / 2.6)
        return image(Pose(open: normalizedLevel(level), breath: breath, listening: true))
    }

    private struct Pose {
        /// Voice level, 0...1.
        var open: Double
        /// -1...1, a slow sine.
        var breath: Double
        var listening: Bool
        static let rest = Pose(open: 0, breath: 0, listening: false)
    }

    /// Linear RMS to 0...1 through dB, like the pill: -50 dB -> 0, -10 dB -> 1.
    private static func normalizedLevel(_ rms: Float) -> Double {
        let r = Double(rms)
        guard r > 0, r.isFinite else { return 0 }
        return min(max((20 * log10(r) + 50) / 40, 0), 1)
    }

    private static func image(_ pose: Pose) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(pose, in: ctx)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Vaani"
        return image
    }

    // MARK: - Drawing (a 16-unit design grid, the same one the small app icons use)

    private static func draw(_ pose: Pose, in ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: 9, y: 9.2)
        ctx.scaleBy(x: 1.3, y: 1.3)
        ctx.translateBy(x: -8, y: -8.2)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.addPath(lotusPath(open: pose.open, breath: pose.breath, listening: pose.listening))
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// The whole mark (bud, two petals, ripple) as one fillable path on the 16-unit grid, y pointing down.
    /// `open` 0...1 opens the petals with the voice; `breath` -1...1 is a slow sine; `swing` scales how far they open.
    static func lotusPath(open: Double, breath: Double, listening: Bool, swing: CGFloat = 1) -> CGPath {
        let open = CGFloat(min(max(open, 0), 1))
        let breath = CGFloat(breath)
        let angle: CGFloat = listening ? (4 + 11 * open * swing + 2.5 * breath) * .pi / 180 : 0
        let lift: CGFloat = listening ? 1 + 0.08 * open * swing : 1
        let budTip: CGFloat = listening ? 2.5 - 0.3 * open * swing - 0.12 * breath : 2.5
        let spread: CGFloat = listening ? 1 + 0.22 * open * swing + 0.04 * breath : 1

        let path = CGMutablePath()
        path.addPath(bud(tip: budTip))
        path.addPath(petal(side: 1, angle: angle, lift: lift))
        path.addPath(petal(side: -1, angle: angle, lift: lift))
        let ripple = CGMutablePath()
        let half = 3.7 * spread
        ripple.move(to: CGPoint(x: 8 - half, y: 12.6))
        ripple.addQuadCurve(to: CGPoint(x: 8 + half, y: 12.6), control: CGPoint(x: 8, y: 14.0 + 0.5 * open))
        path.addPath(ripple.copy(strokingWithWidth: 1.1, lineCap: .round, lineJoin: .round, miterLimit: 4))
        return path
    }

    private static func bud(tip: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let base = CGPoint(x: 8, y: 10.4)
        let height = base.y - tip
        path.move(to: base)
        path.addCurve(to: CGPoint(x: 8, y: tip),
                      control1: CGPoint(x: 6.7, y: base.y - 0.165 * height),
                      control2: CGPoint(x: 6.7, y: tip + 0.316 * height))
        path.addCurve(to: base,
                      control1: CGPoint(x: 9.3, y: tip + 0.316 * height),
                      control2: CGPoint(x: 9.3, y: base.y - 0.165 * height))
        path.closeSubpath()
        return path
    }

    /// A tapered crescent; `side` 1 is the right petal, -1 the left. Opens outward by `angle` about its base.
    private static func petal(side: CGFloat, angle: CGFloat, lift: CGFloat) -> CGPath {
        func m(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: 8 + side * (x - 8), y: y) }
        let base = m(9.2, 11.0)
        let path = CGMutablePath()
        path.move(to: base)
        path.addCurve(to: m(12.3, 4.4), control1: m(12.6, 10.9), control2: m(13.9, 7.0))
        path.addCurve(to: base, control1: m(11.6, 6.9), control2: m(11.0, 10.2))
        path.closeSubpath()
        // In this flipped (y-down) context a positive angle turns clockwise: outward for the right petal.
        var t = CGAffineTransform(translationX: base.x, y: base.y)
            .rotated(by: side * angle)
            .scaledBy(x: lift, y: lift)
            .translatedBy(x: -base.x, y: -base.y)
        return path.copy(using: &t) ?? path
    }
}
