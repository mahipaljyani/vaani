import AppKit
import Carbon.HIToolbox

/// Watches for Ctrl+Option pressed on its own (no Cmd/Shift, no other key) anywhere in macOS,
/// and takes over Esc while a dictation is running. Needs no permission.
///
/// - Modifier keys: `NSEvent` monitors for `flagsChanged`. (An event tap would need Accessibility or Input
///   Monitoring: without them a listen-only tap gets nothing, and creating one prompts.)
/// - Another key pressed with them: while Ctrl+Option is down (and only then), look at which keys are down.
///   (The system's key-press counters are no use here: they refresh only every half second.)
/// - Clicks and scrolls: the same kind of monitor as for the modifier keys.
/// - Esc: a registered hot key, held only while a dictation is active.
///
/// Nothing on the Mac waits for Vaani: these are copies of events, not a filter they pass through. Tap vs hold is
/// timed from the events' own timestamps, so a busy main thread can't turn a quick tap into a hold.
/// Main thread only.
final class HotkeyMonitor {
    /// Ctrl+Option went down.
    var onComboDown: (() -> Void)?
    /// Ctrl+Option released. `interrupted`: something else came with it (see onComboInterrupted).
    var onComboUp: ((_ heldFor: TimeInterval, _ interrupted: Bool) -> Void)?
    /// Another key, Shift/Cmd, a click or a scroll came with Ctrl+Option, so it's a shortcut.
    var onComboInterrupted: (() -> Void)?
    /// Esc was pressed while `escapeArmed`. The app in front doesn't get it.
    var onEscape: (() -> Void)?

    /// While true, Esc belongs to Vaani and is reported through `onEscape`.
    var escapeArmed = false {
        didSet { if escapeArmed != oldValue { escapeArmed ? registerEscape() : unregisterEscape() } }
    }

    /// The keys that are down now, apart from the modifiers (key codes 54 to 63). Replaced in tests.
    var keysDown: () -> Set<CGKeyCode> = {
        Set((0..<128).filter { !(54...63).contains($0) && CGEventSource.keyState(.hidSystemState, key: $0) })
    }

    private var monitors: [Any] = []
    private var comboActive = false
    private var interrupted = false
    private var downAt: TimeInterval = 0
    private var keysAtDown: Set<CGKeyCode> = []   // still down from typing when Ctrl+Option came
    private var watch: Timer?          // runs only while Ctrl+Option is down
    private var releasedTicks = 0
    private var awake: NSObjectProtocol?       // keeps App Nap from slowing the watch
    private var escapeKey: EventHotKeyRef?
    private var escapeHandler: EventHandlerRef?

    /// Starts listening. Calling it again starts afresh (after a permission change).
    func start() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        // Global: events going to other apps. Local: events going to Vaani's own window (My Words).
        let events: NSEvent.EventTypeMask = [.flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handle(event)
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handle(event)
            return event
        }) { monitors.append(local) }
        Log.info("hotkey: listening for Ctrl+Option")
    }

    private func handle(_ event: NSEvent) {
        if event.type == .flagsChanged {
            flagsChanged(event.modifierFlags, at: event.timestamp)
        } else if comboActive {
            interrupt()
        }
    }

    /// `time`: when it happened, in seconds of system uptime.
    func flagsChanged(_ flags: NSEvent.ModifierFlags, at time: TimeInterval) {
        let ctrlOpt = flags.contains(.control) && flags.contains(.option)
        let extra = flags.contains(.command) || flags.contains(.shift)
        if comboActive {
            if !ctrlOpt {
                release(at: time)
            } else if extra {
                interrupt()
            }
        } else if ctrlOpt && !extra {
            comboActive = true
            interrupted = false
            downAt = time
            keysAtDown = keysDown()
            releasedTicks = 0
            let timer = Timer(timeInterval: 0.015, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            watch = timer
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                         reason: "Ctrl+Option is down")
            onComboDown?()
        }
    }

    /// While Ctrl+Option is down: has anything else been pressed?
    private func tick() {
        checkForOtherKeys()
        // The release can go missing (a password box, a system dialog). Don't keep recording because of that.
        let flags = CGEventSource.flagsState(.combinedSessionState)
        releasedTicks = flags.contains(.maskControl) && flags.contains(.maskAlternate) ? 0 : releasedTicks + 1
        if releasedTicks >= 6 { release(at: ProcessInfo.processInfo.systemUptime) }
    }

    func checkForOtherKeys() {
        guard comboActive, !interrupted else { return }
        let down = keysDown()
        keysAtDown.formIntersection(down)      // let go since: pressing it again counts
        if !down.isSubset(of: keysAtDown) { interrupt() }
    }

    private func interrupt() {
        guard !interrupted else { return }
        interrupted = true
        onComboInterrupted?()
    }

    private func release(at time: TimeInterval) {
        guard comboActive else { return }
        checkForOtherKeys()
        comboActive = false
        watch?.invalidate()
        watch = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        onComboUp?(max(0, time - downAt), interrupted)
    }

    // MARK: Esc

    private func registerEscape() {
        if escapeHandler == nil {
            var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetEventDispatcherTarget(), { _, _, refcon in
                guard let refcon else { return OSStatus(eventNotHandledErr) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                // Later, not now: the handler cancels the dictation, which unregisters this very hot key.
                DispatchQueue.main.async { if monitor.escapeArmed { monitor.onEscape?() } }
                return noErr
            }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), &escapeHandler)
        }
        let id = EventHotKeyID(signature: 0x5661_6E69 /* "Vani" */, id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, id, GetEventDispatcherTarget(), 0, &escapeKey)
        if status != noErr { Log.info("hotkey: Esc not available (\(status))") }
    }

    private func unregisterEscape() {
        if let escapeKey { UnregisterEventHotKey(escapeKey) }
        escapeKey = nil
    }
}
