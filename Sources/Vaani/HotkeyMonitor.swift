import AppKit
import Carbon.HIToolbox

/// Watches for Ctrl+Option pressed on its own (no Cmd/Shift, no other key) anywhere in macOS,
/// and lets the app swallow Esc while dictating. Needs Accessibility permission.
final class HotkeyMonitor {
    /// Ctrl+Option went down. Delivered async on main.
    var onComboDown: (() -> Void)?
    /// Ctrl+Option released without another key in between. Delivered async on main.
    var onComboUp: ((_ heldFor: TimeInterval) -> Void)?
    /// Another key or modifier joined Ctrl+Option, so it's a shortcut, not dictation. Async on main.
    var onComboInterrupted: (() -> Void)?
    /// Esc pressed. Return true to swallow it (called synchronously on main).
    var onEscape: (() -> Bool)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var comboActive = false
    private var interrupted = false
    private var downAt: TimeInterval = 0

    var isRunning: Bool { tap != nil }

    /// Returns false if the event tap can't be created (Accessibility not granted yet).
    func start() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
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
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.info("hotkey: listening for Ctrl+Option")
        return true
    }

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
                    if !interrupted {
                        let held = ProcessInfo.processInfo.systemUptime - downAt
                        DispatchQueue.main.async { self.onComboUp?(held) }
                    }
                } else if extra && !interrupted {
                    interrupted = true
                    DispatchQueue.main.async { self.onComboInterrupted?() }
                }
            } else if ctrlOpt && !extra {
                comboActive = true
                interrupted = false
                downAt = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async { self.onComboDown?() }
            }

        case .keyDown:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if code == kVK_Escape, onEscape?() == true {
                if comboActive { interrupted = true }
                return nil
            }
            if comboActive && !interrupted {
                interrupted = true
                DispatchQueue.main.async { self.onComboInterrupted?() }
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}
