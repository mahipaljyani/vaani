import AppKit
import Carbon.HIToolbox
import os

/// Watches for Ctrl+Option pressed on its own (no Cmd/Shift, no other key) anywhere in macOS,
/// and swallows Esc while a dictation is running. Needs Accessibility permission.
///
/// The event tap runs on its own thread. Every key press on the Mac passes through an active tap and waits
/// for it, so the tap never waits on the main thread (which starts the mic and draws the pill). Tap vs hold is
/// timed from the events' own timestamps, so a late callback can't turn a quick tap into a hold.
final class HotkeyMonitor {
    /// Ctrl+Option went down. Delivered async on main.
    var onComboDown: (() -> Void)?
    /// Ctrl+Option released. `interrupted`: something else came with it (see onComboInterrupted). Async on main.
    var onComboUp: ((_ heldFor: TimeInterval, _ interrupted: Bool) -> Void)?
    /// Another key, Shift/Cmd, a click or a scroll came with Ctrl+Option, so it's a shortcut. Async on main.
    var onComboInterrupted: (() -> Void)?
    /// Esc was pressed while `escapeArmed` and swallowed. Async on main.
    var onEscape: (() -> Void)?

    /// While true, Esc is swallowed and reported through `onEscape`. Set it from any thread.
    var escapeArmed: Bool {
        get { armed.withLock { $0 } }
        set { armed.withLock { $0 = newValue } }
    }

    private let armed = OSAllocatedUnfairLock(initialState: false)
    private var tap: CFMachPort?          // set once on main, before the tap thread starts
    // Tap thread only.
    private var comboActive = false
    private var interrupted = false
    private var downAt: TimeInterval = 0

    var isRunning: Bool { tap != nil }

    /// Main thread. Returns false if the event tap can't be created (Accessibility not granted yet).
    func start() -> Bool {
        if tap != nil { return true }
        // Clicks and scrolls too: Ctrl+Option+click is a shortcut in some apps, not a dictation.
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = types.reduce(0) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.info("hotkey: event tap not created (Accessibility not granted?)")
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "Vaani hotkey"
        thread.qualityOfService = .userInteractive
        thread.start()
        Log.info("hotkey: listening for Ctrl+Option")
        return true
    }

    /// Tap thread.
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }

        case .flagsChanged:
            let f = event.flags
            let ctrlOpt = f.contains(.maskControl) && f.contains(.maskAlternate)
            let extra = f.contains(.maskCommand) || f.contains(.maskShift)
            if comboActive {
                if !ctrlOpt {
                    comboActive = false
                    let held = max(0, Self.time(of: event) - downAt)
                    let wasInterrupted = interrupted
                    DispatchQueue.main.async { self.onComboUp?(held, wasInterrupted) }
                } else if extra && !interrupted {
                    interrupted = true
                    DispatchQueue.main.async { self.onComboInterrupted?() }
                }
            } else if ctrlOpt && !extra {
                comboActive = true
                interrupted = false
                downAt = Self.time(of: event)
                DispatchQueue.main.async { self.onComboDown?() }
            }

        case .keyDown:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if code == kVK_Escape, escapeArmed {
                if comboActive { interrupted = true }
                DispatchQueue.main.async { self.onEscape?() }
                return nil
            }
            if comboActive && !interrupted {
                interrupted = true
                DispatchQueue.main.async { self.onComboInterrupted?() }
            }

        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            if comboActive && !interrupted {
                interrupted = true
                DispatchQueue.main.async { self.onComboInterrupted?() }
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// When the event happened, in seconds of system uptime (the clock of `ProcessInfo.systemUptime`).
    /// CGEvent timestamps are documented as nanoseconds but are mach ticks on Apple silicon, so take whichever
    /// reading lands within a minute of now. Falls back to the current time (for example, synthetic events have 0).
    static func time(of event: CGEvent) -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        let ts = event.timestamp
        guard ts > 0 else { return now }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let fromTicks = Double(ts) * Double(timebase.numer) / Double(timebase.denom) / 1e9
        let fromNanos = Double(ts) / 1e9
        for candidate in [fromTicks, fromNanos] where candidate <= now + 0.01 && now - candidate < 60 {
            return candidate
        }
        return now
    }
}
