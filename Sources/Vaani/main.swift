import AppKit

let arguments = CommandLine.arguments

func argument(after flag: String) -> String? {
    guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

// Test mode: Vaani --transcribe-file speech.wav [--engine claude|apple]
if let path = argument(after: "--transcribe-file") {
    let engine = argument(after: "--engine") ?? "claude"
    if engine == "apple" {
        FileTranscribeTest.run(path: path, transcriber: AppleTranscriber(language: Settings.shared.language))
    }
    guard let token = TokenProvider.shared.validToken() else {
        print("No valid Claude Code sign-in found in the keychain.")
        exit(3)
    }
    FileTranscribeTest.run(
        path: path,
        transcriber: ClaudeTranscriber(token: token.accessToken, language: Settings.shared.language, keyterms: Settings.shared.keyterms)
    )
}

// Live pill demo (no mic/network): Vaani --demo
if arguments.contains("--demo") { DemoMode.run() }

// Design check: Vaani --render-preview out.png
if let path = argument(after: "--render-preview") {
    MainActor.assumeIsolated { PreviewRenderer.render(to: path) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
