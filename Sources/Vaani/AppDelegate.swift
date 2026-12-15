import AppKit
import AVFoundation
import ServiceManagement
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let hotkeys = HotkeyMonitor()
    private var controller: DictationController!
    private var trustTimer: Timer?
    private var iconTimer: Timer?
    private var phaseWatch: AnyCancellable?
    private let iconStart = Date()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            Log.info("another Vaani is already running; quitting")
            NSApp.terminate(nil)
            return
        }

        controller = DictationController()
        hotkeys.onComboDown = { [weak self] in self?.controller.comboDown() }
        hotkeys.onComboUp = { [weak self] held, interrupted in self?.controller.comboUp(heldFor: held, interrupted: interrupted) }
        hotkeys.onComboInterrupted = { [weak self] in self?.controller.comboInterrupted() }
        hotkeys.onEscape = { [weak self] in self?.controller.escape() }
        controller.onActiveChange = { [weak self] active in self?.hotkeys.escapeArmed = active }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = BrandIcon.menuBarImage()
        statusItem.button?.setAccessibilityLabel("Vaani")
        // While dictating, the lotus petals open and pulse with your voice.
        phaseWatch = controller.model.$phase.removeDuplicates().sink { [weak self] phase in
            DispatchQueue.main.async { self?.setIconAnimating(phase != .idle) }
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()

        // Ask for everything up front, so all the prompts come together on first launch.
        AVCaptureDevice.requestAccess(for: .audio) { granted in Log.info("microphone access: \(granted)") }
        AppleTranscriber.authorize { ok in Log.info("speech recognition access: \(ok)") }
        startHotkeys(prompt: true)
        ClaudeStandby.shared.start()
        Log.info("Vaani started")
    }

    private func setIconAnimating(_ on: Bool) {
        if on {
            guard iconTimer == nil else { return }
            iconTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
                guard let self else { return }
                let t = Date().timeIntervalSince(self.iconStart)
                self.statusItem.button?.image = BrandIcon.menuBarImage(phase: t, level: self.controller.model.level)
            }
        } else {
            iconTimer?.invalidate()
            iconTimer = nil
            statusItem.button?.image = BrandIcon.menuBarImage()
        }
    }

    // MARK: Accessibility + hotkey

    private func startHotkeys(prompt: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        if AXIsProcessTrustedWithOptions(options), hotkeys.start() {
            trustTimer?.invalidate()
            trustTimer = nil
            rebuildMenu()
            return
        }
        if trustTimer == nil {
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.startHotkeys(prompt: false)
            }
        }
        rebuildMenu()
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) { rebuildMenu() }

    private func rebuildMenu() {
        guard let menu = statusItem?.menu else { return }
        menu.removeAllItems()
        let settings = Settings.shared

        menu.addItem(label("Tap ⌃⌥ to dictate · hold to talk · esc cancels"))
        if hotkeys.isRunning {
            menu.addItem(label("Ready"))
        } else {
            menu.addItem(action("Allow Accessibility so ⌃⌥ works…", #selector(openAccessibility)))
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            menu.addItem(action("Allow Microphone…", #selector(openMicrophone)))
        }

        menu.addItem(.separator())
        let recent = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
        recent.submenu = recentMenu()
        menu.addItem(recent)
        menu.addItem(action("My Words\u{2026}", #selector(editWords)))

        menu.addItem(.separator())
        menu.addItem(label("Transcription"))
        for choice in EngineChoice.allCases {
            let item = action(choice.title, #selector(pickEngine(_:)))
            item.representedObject = choice.rawValue
            item.state = settings.engine == choice ? .on : .off
            item.indentationLevel = 1
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(label("Instant start (keep Claude connected)"))
        for mode in KeepWarm.allCases {
            let item = action(mode.title, #selector(pickKeepWarm(_:)))
            item.representedObject = mode.rawValue
            item.state = settings.keepWarm == mode ? .on : .off
            item.indentationLevel = 1
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let enter = action("Press Return when a hold ends", #selector(toggleEnter))
        enter.state = settings.enterAfterHold ? .on : .off
        menu.addItem(enter)
        let login = action("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(action("Quit Vaani", #selector(quit), key: "q"))
    }

    /// The last 25 dictations, newest first. Clicking one pastes it where you're typing (no Return).
    private func recentMenu() -> NSMenu {
        let sub = NSMenu()
        let items = History.items
        if items.isEmpty { sub.addItem(label("Nothing yet")) }
        for text in items {
            let item = action(History.title(text), #selector(pasteRecent(_:)))
            item.representedObject = text
            item.toolTip = text.count > 600 ? String(text.prefix(600)) + "\u{2026}" : text
            sub.addItem(item)
        }
        if !items.isEmpty {
            sub.addItem(.separator())
            sub.addItem(action("Clear Menu", #selector(clearRecent)))
        }
        return sub
    }

    private func label(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func pickEngine(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let choice = EngineChoice(rawValue: raw) {
            Settings.shared.engine = choice
            Log.info("engine set to \(raw)")
            ClaudeStandby.shared.settingsChanged()
        }
    }

    @objc private func pickKeepWarm(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = KeepWarm(rawValue: raw) {
            Settings.shared.keepWarm = mode
            Log.info("keep warm set to \(raw)")
            ClaudeStandby.shared.settingsChanged()
        }
    }

    @objc private func toggleEnter() { Settings.shared.enterAfterHold.toggle() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            Log.info("open at login failed: \(error)")
        }
    }

    @objc private func openAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openMicrophone() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    @objc private func pasteRecent(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        // Let the menu close and focus settle back on the text box first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            TextInserter.insertWhenKeysReleased(text, pressEnter: false)
        }
    }

    @objc private func editWords() { WordsWindow.show() }

    @objc private func clearRecent() { History.clear() }

    @objc private func quit() { NSApp.terminate(nil) }
}
