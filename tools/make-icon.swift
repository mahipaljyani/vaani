#!/usr/bin/env swift
// Draws Vaani's app icon, the "Sound Lotus", and builds Resources/AppIcon.icns.
//
//   swift tools/make-icon.swift
//
// Writes build/AppIcon.iconset (16...512 px, each size once) and Resources/AppIcon.icns (via iconutil).
// Pure CoreGraphics, no randomness: the same script always produces the same pixels.
//
// The mark: a lotus bud with petals drawn as sound arcs opening from one centre point, and ripples
// (water / sound) below, glowing rose -> orchid on dark plum glass, like the dictation pill.
// Sizes up to 64 px use a simplified mark (bud, one pair of petals, one ripple) so it stays crisp.

import AppKit
import SwiftUI // only for Apple's continuous-corner rounded rectangle
import UniformTypeIdentifiers

// MARK: - Paths

let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let script = URL(fileURLWithPath: #filePath, relativeTo: cwd).standardizedFileURL
let root = script.deletingLastPathComponent().deletingLastPathComponent()
let iconset = root.appendingPathComponent("build/AppIcon.iconset")
let icns = root.appendingPathComponent("Resources/AppIcon.icns")

// MARK: - Palette (sRGB)

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}
let roseLight = rgb(1.00, 0.74, 0.86)
let rose = rgb(1.00, 0.47, 0.67)
let pinkOrchid = rgb(0.91, 0.45, 0.86)
let orchid = rgb(0.69, 0.47, 1.00)
let violet = rgb(0.52, 0.47, 1.00)
let plumTop = rgb(0.165, 0.090, 0.200)
let plumMid = rgb(0.085, 0.052, 0.112)
let plumBottom = rgb(0.040, 0.028, 0.058)

func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: locations)!
}

// MARK: - Geometry (mark drawn in a 200 x 200 box, y down; placed on the 1024 icon canvas)

let body = CGRect(x: 100, y: 100, width: 824, height: 824) // macOS icon grid
let bodyPath = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: body).cgPath

func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func mirrored(_ q: CGPoint) -> CGPoint { p(200 - q.x, q.y) }

/// A crescent petal: outer curve from the base to the tip, inner curve back. Right side; `mirror` for the left.
func crescent(_ base: CGPoint, _ o1: CGPoint, _ o2: CGPoint, _ tip: CGPoint, _ i2: CGPoint, _ i1: CGPoint,
              mirror: Bool) -> CGPath {
    let m: (CGPoint) -> CGPoint = mirror ? mirrored : { $0 }
    let path = CGMutablePath()
    path.move(to: m(base))
    path.addCurve(to: m(tip), control1: m(o1), control2: m(o2))
    path.addCurve(to: m(base), control1: m(i2), control2: m(i1))
    path.closeSubpath()
    return path
}

let bud: CGPath = {
    let path = CGMutablePath()
    path.move(to: p(100, 150))
    path.addCurve(to: p(100, 46), control1: p(77, 128), control2: p(77, 84))
    path.addCurve(to: p(100, 150), control1: p(123, 84), control2: p(123, 128))
    path.closeSubpath()
    return path
}()

/// Full mark: two petals a side, each a thick sound arc opening from the base.
let petals: CGPath = {
    let path = CGMutablePath()
    for mirror in [false, true] {
        path.addPath(crescent(p(107, 151), p(144, 148), p(154, 104), p(129, 68), p(133, 104), p(125, 140), mirror: mirror))
        path.addPath(crescent(p(115, 158), p(170, 156), p(190, 112), p(162, 86), p(162, 118), p(150, 148), mirror: mirror))
    }
    return path
}()

let ripples: [(CGPath, CGFloat)] = {
    let a = CGMutablePath()
    a.move(to: p(52, 172))
    a.addCurve(to: p(100, 174), control1: p(66, 166), control2: p(84, 167))
    a.addCurve(to: p(148, 172), control1: p(116, 181), control2: p(134, 180))
    let b = CGMutablePath()
    b.move(to: p(76, 187))
    b.addCurve(to: p(124, 187), control1: p(90, 181), control2: p(110, 193))
    return [(a, 8), (b, 6)]
}()

/// Small sizes (16, 32 and 64 px) use their own mark, drawn on a 16 px grid and scaled by whole numbers:
/// a narrow bud, one pair of petals flaring out like a cup, and one ripple, with clear gaps between them.
let smallBud: CGPath = {
    let path = CGMutablePath()
    path.move(to: p(8, 10.4))
    path.addCurve(to: p(8, 2.5), control1: p(6.7, 9.1), control2: p(6.7, 5.0))
    path.addCurve(to: p(8, 10.4), control1: p(9.3, 5.0), control2: p(9.3, 9.1))
    path.closeSubpath()
    return path
}()

/// Tapered crescents, like the large mark's inner petals.
let smallPetals: CGPath = {
    let path = CGMutablePath()
    for mirror in [false, true] {
        let m: (CGPoint) -> CGPoint = { mirror ? p(16 - $0.x, $0.y) : $0 }
        path.move(to: m(p(9.2, 11.0)))
        path.addCurve(to: m(p(12.3, 4.4)), control1: m(p(12.6, 10.9)), control2: m(p(13.9, 7.0)))
        path.addCurve(to: m(p(9.2, 11.0)), control1: m(p(11.6, 6.9)), control2: m(p(11.0, 10.2)))
        path.closeSubpath()
    }
    return path
}()

let smallRipple: CGPath = {
    let path = CGMutablePath()
    path.move(to: p(4.3, 12.6))
    path.addQuadCurve(to: p(11.7, 12.6), control: p(8, 14.0))
    return path
}()

// MARK: - Drawing helpers

/// Draws only the blurred shadow of `content` (a glow): content is drawn far off-canvas and its shadow is offset back.
func glow(_ ctx: CGContext, blur: CGFloat, color: CGColor, _ content: () -> Void) {
    let shift: CGFloat = 8000
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: shift, height: 0), blur: blur, color: color)
    ctx.translateBy(x: -shift / ctx.ctm.a, y: 0)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    content()
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func fill(_ ctx: CGContext, _ path: CGPath, _ g: CGGradient, from a: CGPoint, to b: CGPoint) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

func stroke(_ ctx: CGContext, _ path: CGPath, width: CGFloat, _ g: CGGradient, from a: CGPoint, to b: CGPoint) {
    let outline = path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 4)
    fill(ctx, outline, g, from: a, to: b)
}

let petalGradient = gradient([roseLight, rose, pinkOrchid, orchid], [0, 0.3, 0.62, 1])
let budGradient = gradient([roseLight, rose, pinkOrchid], [0, 0.45, 1])
let rippleGradient = gradient([orchid, violet, orchid], [0, 0.5, 1])

// MARK: - The icon

/// Draws the icon into a px x px context. Everything is laid out on the 1024 canvas and scaled.
func drawIcon(_ ctx: CGContext, px: Int) {
    let s = CGFloat(px) / 1024
    let small = px <= 64
    ctx.saveGState()
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: s, y: -s) // 1024 canvas, y down. (Shadow offsets and blurs stay in device pixels.)

    // Drop shadow under the tile (Big Sur style): a soft one and a tight contact one.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * s), blur: 26 * s, color: rgb(0, 0, 0, 0.34))
    ctx.addPath(bodyPath)
    ctx.setFillColor(plumBottom)
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -2 * s), blur: 4 * s, color: rgb(0, 0, 0, 0.30))
    ctx.addPath(bodyPath)
    ctx.setFillColor(plumBottom)
    ctx.fillPath()
    ctx.restoreGState()

    // Glass body.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    ctx.drawLinearGradient(gradient([plumTop, plumMid, plumBottom], [0, 0.5, 1]), start: p(512, 100), end: p(512, 924), options: [])
    // Light pooling behind the flower.
    ctx.drawRadialGradient(gradient([rgb(0.93, 0.42, 0.80, 0.30), rgb(0.70, 0.40, 1.00, 0.10), rgb(0.6, 0.4, 1, 0)], [0, 0.55, 1]),
                           startCenter: p(512, 560), startRadius: 0, endCenter: p(512, 560), endRadius: 430, options: [])
    // Glass lift on the upper half.
    ctx.drawLinearGradient(gradient([rgb(1, 1, 1, 0.075), rgb(1, 1, 1, 0)]), start: p(512, 100), end: p(512, 520), options: [])
    // Rim light: rose -> orchid hairline (inner half of the stroke shows), with a little bloom.
    let rimWidth: CGFloat = small ? 1024 / CGFloat(px) * 1.5 : 12
    let rim = bodyPath.copy(strokingWithWidth: rimWidth, lineCap: .round, lineJoin: .round, miterLimit: 4)
    let rimGradient = gradient([rose, pinkOrchid, orchid], [0, 0.5, 1])
    if !small {
        glow(ctx, blur: 34 * s, color: rgb(0.85, 0.45, 0.95, 0.55)) {
            ctx.addPath(rim); ctx.setFillColor(rgb(1, 1, 1)); ctx.fillPath()
        }
    }
    ctx.saveGState()
    ctx.setAlpha(small ? 0.75 : 0.9)
    fill(ctx, rim, rimGradient, from: p(140, 900), to: p(900, 130))
    ctx.restoreGState()
    // A bright top edge, like the pill's inner highlight.
    ctx.saveGState()
    ctx.addPath(bodyPath.copy(strokingWithWidth: small ? 1024 / CGFloat(px) * 1.2 : 6, lineCap: .round, lineJoin: .round, miterLimit: 4))
    ctx.clip()
    ctx.drawLinearGradient(gradient([rgb(1, 1, 1, 0.45), rgb(1, 1, 1, 0)]), start: p(512, 100), end: p(512, 360), options: [])
    ctx.restoreGState()
    ctx.restoreGState()

    // The mark.
    let top = p(100, 40)
    ctx.saveGState()
    if small {
        ctx.scaleBy(x: 64, y: 64) // the 16 px design grid
        let stroked = smallPetals
        let ripple = smallRipple.copy(strokingWithWidth: 1.1, lineCap: .round, lineJoin: .round, miterLimit: 4)
        glow(ctx, blur: 2.2 * CGFloat(px) / 16, color: rgb(0.93, 0.42, 0.85, 0.5)) {
            ctx.setFillColor(rgb(1, 1, 1)); ctx.addPath(smallBud); ctx.addPath(stroked); ctx.addPath(ripple); ctx.fillPath()
        }
        fill(ctx, smallBud, budGradient, from: p(8, 2.5), to: p(8, 10.4))
        fill(ctx, stroked, petalGradient, from: p(8, 4.6), to: p(8, 11.4))
        fill(ctx, ripple, rippleGradient, from: p(4, 0), to: p(12, 0))
    } else {
        let k: CGFloat = 3.2
        ctx.translateBy(x: 512 - 100 * k, y: 520 - 116 * k)
        ctx.scaleBy(x: k, y: k)
        func mark() {
            ctx.addPath(bud); ctx.addPath(petals); ctx.fillPath()
            for (r, w) in ripples {
                ctx.addPath(r.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 4)); ctx.fillPath()
            }
        }
        // Bloom: a wide soft glow and a tight one.
        glow(ctx, blur: 90 * s, color: rgb(0.93, 0.42, 0.85, 0.75)) { ctx.setFillColor(rgb(1, 1, 1)); mark() }
        glow(ctx, blur: 22 * s, color: rgb(1.0, 0.55, 0.85, 0.65)) { ctx.setFillColor(rgb(1, 1, 1)); mark() }
        fill(ctx, petals, petalGradient, from: p(100, 64), to: p(100, 160))
        fill(ctx, bud, budGradient, from: top, to: p(100, 150))
        // A sliver of light down the bud.
        let sheen = CGMutablePath()
        sheen.move(to: p(99, 62))
        sheen.addCurve(to: p(95, 134), control1: p(91, 84), control2: p(90, 112))
        ctx.saveGState()
        ctx.addPath(sheen.copy(strokingWithWidth: 3, lineCap: .round, lineJoin: .round, miterLimit: 4))
        ctx.setFillColor(rgb(1, 1, 1, 0.55))
        ctx.fillPath()
        ctx.restoreGState()
        for (r, w) in ripples { stroke(ctx, r, width: w, rippleGradient, from: p(52, 0), to: p(148, 0)) }
    }
    ctx.restoreGState()
    ctx.restoreGState()
}

// MARK: - Output

func png(px: Int) -> Data {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    drawIcon(ctx, px: px)
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

let fm = FileManager.default
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
// Each pixel size once: macOS picks by pixels, so the usual @1x/@2x duplicates, and a 1024 px image that a menu-bar
// app never shows, would only make the app 1 MB bigger.
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32@2x", 64), ("128x128", 128), ("256x256", 256),
                   ("256x256@2x", 512)] {
    try png(px: px).write(to: iconset.appendingPathComponent("icon_\(name).png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write("iconutil failed\n".data(using: .utf8)!)
    exit(1)
}
print("Wrote \(iconset.path)")
print("Wrote \(icns.path)")
