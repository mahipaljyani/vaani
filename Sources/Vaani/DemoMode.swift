import AppKit

/// `Vaani --demo`: plays a scripted dictation in the real floating pill (no mic, no network), then quits.
/// Prints the pill's screen rect (Quartz coordinates: origin top-left) so it can be screen-captured.
enum DemoMode {
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let model = DictationModel()
        let panel = PillPanel(model: model)

        let words = ("Hey, can you go ahead and check the build logs for the Vaani project and tell me what failed? "
            + "If it's the signing step again, rerun it with the release identity, push the fix, and let the team know "
            + "in the channel once the new build is installed. Also remind me tomorrow morning to update the README.")
            .split(separator: " ").map(String.init)
        var shown = 0
        let start = Date()

        model.engine = "Claude"
        model.mode = .toggle
        model.phase = .listening
        panel.present()
        let f = panel.frame
        let primaryHeight: CGFloat = NSScreen.screens.first?.frame.height ?? f.maxY
        let top: CGFloat = primaryHeight - f.maxY
        let rect: [Int] = [Int(f.minX), Int(top), Int(f.width), Int(f.height)]
        print("PILL_RECT " + rect.map(String.init).joined(separator: ","))
        fflush(stdout)

        // Fake voice level, 30 Hz.
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            guard model.phase == .listening else { model.level = 0; return }
            let t: Double = Date().timeIntervalSince(start)
            let fast: Double = abs(sin(t * 5.3))
            let slow: Double = 0.6 + 0.4 * sin(t * 1.7)
            let level: Double = 0.04 + 0.12 * fast * slow
            model.level = Float(level)
        }
        // Words arrive; every 5 words the phrase is committed.
        Timer.scheduledTimer(withTimeInterval: 0.28, repeats: true) { timer in
            guard shown < words.count else { timer.invalidate(); return }
            shown += 1
            let committedCount = (shown / 5) * 5
            model.committed = words[..<committedCount].joined(separator: " ")
            model.interim = words[committedCount..<shown].joined(separator: " ")
        }
        let total = 0.28 * Double(words.count)
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.3) {
            model.phase = .finishing
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 0.9) {
            model.committed = words.joined(separator: " ")
            model.interim = ""
            model.sentWithReturn = false
            model.succeeded = true
            model.phase = .idle
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 1.6) { panel.dismiss() }
        DispatchQueue.main.asyncAfter(deadline: .now() + total + 2.2) { exit(0) }
        app.run()
        exit(0)
    }
}
