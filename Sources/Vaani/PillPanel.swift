import AppKit
import SwiftUI

/// The floating pill. A non-activating, click-through panel: it never takes focus from the app being typed in.
final class PillPanel: NSPanel {
    private let presence = PillPresence(stage: .hidden)
    /// Bumped by every present()/dismiss(), so a finished fade-out can tell it was overtaken.
    private var generation = 0
    /// True between present() and dismiss().
    private var presented = false

    /// Window fade timings; they match Animation.pillEnter / .pillExit used for the scale.
    private static let enterDuration: TimeInterval = 0.28
    private static let exitDuration: TimeInterval = 0.14
    /// Gap between the bottom of the screen's visible frame (top of the Dock) and the pill.
    private static let gapAboveDock: CGFloat = 20

    init(model: DictationModel) {
        super.init(contentRect: NSRect(origin: .zero, size: PillMetrics.panelSize),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false // SwiftUI draws the glow
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        tabbingMode = .disallowed
        alphaValue = 0

        let host = NSHostingView(rootView: PillView(model: model, presence: presence))
        host.sizingOptions = [] // the panel has a fixed size; don't let SwiftUI resize it
        host.frame = NSRect(origin: .zero, size: PillMetrics.panelSize)
        host.autoresizingMask = [.width, .height]
        contentView = host
    }

    // Never key, never main: the user's text field keeps focus.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Borderless windows may sit partly below the visible frame (the glow margin overlaps the Dock).
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Shows the pill above the Dock on the screen with the mouse pointer. Calling it again while shown keeps it shown;
    /// calling it during a fade-out turns the fade around from where it is.
    func present() {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if presented {
            orderFrontRegardless()
            return
        }
        presented = true
        generation += 1
        let gen = generation

        let wasVisible = isVisible // true when caught mid fade-out
        if !wasVisible {
            positionOnMouseScreen()
            alphaValue = 0
            orderFrontRegardless()
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.enterDuration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1) // ease-out
            self.animator().alphaValue = 1
        }

        let animation: Animation? = reduceMotion ? nil : .pillEnter
        if wasVisible {
            // Turn the exit around from its current scale.
            withAnimation(animation) { presence.stage = .shown }
        } else {
            // Let the panel draw one frame at the "hidden" pose, then rise into place.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen, self.presented else { return }
                withAnimation(animation) { self.presence.stage = .shown }
            }
        }
    }

    /// Fades the pill out, then removes it. A present() arriving mid-fade wins.
    func dismiss() {
        guard presented else { return }
        presented = false
        generation += 1
        let gen = generation
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.exitDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, !self.presented else { return }
                self.orderOut(nil)
                // Reset off screen, ready for the next entrance.
                self.presence.stage = .hidden
            }
        })
        withAnimation(reduceMotion ? nil : .pillExit) { presence.stage = .leaving }
    }

    private func positionOnMouseScreen() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = PillMetrics.panelSize
        let origin = NSPoint(x: (visible.midX - size.width / 2).rounded(),
                             y: (visible.minY + Self.gapAboveDock - PillMetrics.bottomInset).rounded())
        setFrame(NSRect(origin: origin, size: size), display: false)
    }
}
