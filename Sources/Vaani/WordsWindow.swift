import AppKit

/// "My Words": names and terms to listen for, one per line. You can dictate into it too.
final class WordsWindow: NSObject, NSWindowDelegate {
    private static var current: WordsWindow?

    private let window: NSWindow
    private let text: NSTextView

    /// Opens the window, or brings it forward if it's already open (main thread).
    static func show() {
        if current == nil { current = WordsWindow() }
        NSApp.activate(ignoringOtherApps: true)
        current?.window.makeKeyAndOrderFront(nil)
    }

    private override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 340),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let scroll = NSTextView.scrollableTextView()
        text = scroll.documentView as! NSTextView
        super.init()

        let hint = NSTextField(wrappingLabelWithString:
            "Names and terms Vaani should listen for, one per line. They're sent to Claude with your dictation.")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        text.string = Settings.shared.keyterms.joined(separator: "\n")
        text.font = .systemFont(ofSize: 14)
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.isRichText = false
        text.allowsUndo = true
        text.isContinuousSpellCheckingEnabled = false      // these are words the dictionary doesn't know
        text.isAutomaticSpellingCorrectionEnabled = false
        text.setAccessibilityLabel("My Words")
        scroll.borderType = .bezelBorder

        let cancel = NSButton(title: "Cancel", target: window, action: #selector(NSWindow.close))
        cancel.keyEquivalent = "\u{1B}"
        let save = NSButton(title: "Save", target: self, action: #selector(saveWords))
        save.keyEquivalent = "s"                           // Return adds a line
        save.keyEquivalentModifierMask = .command
        save.toolTip = "\u{2318}S"
        let buttons = NSStackView(views: [NSView(), cancel, save])

        let stack = NSStackView(views: [hint, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        for view in [hint, scroll, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        window.title = "My Words"
        window.contentView = stack
        window.contentMinSize = NSSize(width: 280, height: 240)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.initialFirstResponder = text
        window.center()
        Self.addEditMenu()
    }

    @objc private func saveWords() {
        let words = Settings.words(from: text.string)
        if words != Settings.shared.keyterms {
            Settings.shared.keyterms = words
            Log.info("my words saved (\(words.count))")
            ClaudeStandby.shared.wordsChanged()
        }
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        Self.current = nil
        NSApp.hide(nil)   // give focus back to the app you were in
    }

    /// A menu-bar app has no Edit menu, and without one ⌘V (so dictation too), ⌘C and ⌘Z do nothing in a text box.
    private static func addEditMenu() {
        guard NSApp.mainMenu == nil else { return }
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(item)
        NSApp.mainMenu = main
    }
}
