# Vaani

A tiny macOS menu-bar dictation app. Speak into any text box in any app.

It doesn't ask to control your Mac: your words are copied and you press ⌘V. Or turn on **Paste for Me** and Vaani does it.

| Ctrl+Option | What happens |
|---|---|
| **Tap** | Starts listening. Tap again to stop: the text is copied, or pasted for you to review. Nothing is sent. |
| **Hold** | Listens while held. Release: the text is copied. With Paste for Me it's pasted and Return is pressed (turn that off in the menu). |
| **Esc** | Cancels. Nothing is copied or pasted. |

Ctrl+Option with another key, Shift/Cmd, a click or a scroll is treated as a shortcut: nothing is sent anywhere.
With Paste for Me, if you switch to another app while the text is finishing, it's copied instead of pasted (press ⌘V), so it never lands,
or presses Return, somewhere you didn't mean. A tap that's never tapped again stops by itself after 10 minutes.

A floating pill at the bottom of the screen shows the live transcript, up to four lines. Lines stay put once written;
when a fifth starts, the text scrolls up a line, like a paragraph being typed. The pill never takes focus from the app
you're typing in.

**Recent Dictations** in the menu lists your last 25. Click one to use it again: pasted where you're typing (no Return), or copied.
They are kept on this Mac only (in Vaani's preferences, never in the log); **Clear Menu** erases them.

**My Words** in the menu is a list of names and terms Vaani should listen for, one per line, so "Vaani" doesn't come out
as "Vani". The list is sent to Claude with your dictation, and used by the on-device recognizer too.

## Permissions

| macOS asks for | Why |
|---|---|
| **Microphone** | To hear you. |
| **Speech Recognition** | For the on-device fallback. |
| **Accessibility** (called **System & App Protection Override** since macOS 27.3) | Only if you turn on **Paste for Me**. |

macOS has no permission just for pasting: an app that presses ⌘V in another app has to be allowed to control it, which
is why that screen sounds so broad. Vaani uses it to press ⌘V and Return, nothing else. Leave Paste for Me off and Vaani
never asks for it: the ⌃⌥ and Esc keys work without it. If you allow only some apps, Vaani pastes in those and copies
everywhere else. Coming from Vaani 1.0 with Accessibility already allowed, Paste for Me starts on.

## Transcription

- **Claude** (default): the same real-time speech-to-text WebSocket Claude Code's `/voice` uses
  (`wss://api.anthropic.com/api/ws/speech_to_text/voice_stream`, Deepgram Nova-3 behind it),
  signed in with your existing Claude Code login from the macOS Keychain. No separate login.
- **On-device** (fallback): Apple's speech recognizer, offline, never Apple's servers (if your language's offline model
  isn't installed, Vaani says so). Used automatically when Claude can't be reached,
  the sign-in is missing or expired, or the connection drops mid-dictation (the whole recording is replayed into it).

Pick Claude only, on-device only, or auto in the menu-bar menu. With Claude only there is nothing to fall back to,
so a slow connection (a phone hotspot in a moving car) gets time to catch up instead of failing: Vaani keeps listening
even when no text comes back yet, and waits longer for the final text. If Claude never answers, the pill says so.

**Instant start:** opening a connection to Claude takes about 1.2 s, so Vaani keeps one idle connection open in the
background (refreshed every few minutes, after sleep and on network changes). Dictation then starts streaming immediately.
Turn it off or limit it to 15 minutes after use in the menu. Audio goes out in 40 ms chunks for snappier live text.

**Quick mic, free keyboard:** between dictations Vaani keeps the audio engine built but stopped, so the mic starts
sooner while staying off (no orange dot until you press; Bluetooth inputs get a fresh engine each time). The mic
starts and stops off the main thread. Vaani only gets copies of modifier-key events and times taps from the events
themselves, so your keystrokes never wait on it and a quick tap is never mistaken for a hold. It doesn't read what you
type: only while ⌃⌥ is down does it check whether another key is down too, to tell a shortcut from a dictation.

Caveats: the Claude endpoint is internal and undocumented, so a Claude Code update can change it. It uses your
Claude subscription sign-in outside Claude Code. When the sign-in is about to expire, Vaani asks Claude Code itself
to refresh it (a one-line headless `claude -p` call); it never edits Claude Code's credentials.

## Download

Get `Vaani.dmg` from the [latest release](https://github.com/mahipaljyani/vaani/releases/latest) (Apple silicon, macOS 14
or later), open it and drag Vaani to Applications.
It's signed and notarized by Apple.

## Build and install

```bash
./build.sh install     # builds, signs, copies to ~/Applications/Vaani.app and starts it
```

First launch asks for **Microphone** and **Speech Recognition** (see [Permissions](#permissions)).

Vaani is built to stay tiny: the app is under 1 MB (Apple silicon, macOS 14 or later), with no dependencies.

`./build.sh release` makes a notarized `build/Vaani.dmg` to share. It needs a Developer ID certificate and, once,
`xcrun notarytool store-credentials vaani`.

## Testing

`swift test` covers the ⌃⌥ shortcut, the four-line transcript, My Words, Recent Dictations and log trimming. Without a microphone:

```bash
say -o /tmp/t.aiff "Hello from Vaani"
~/Applications/Vaani.app/Contents/MacOS/Vaani --transcribe-file /tmp/t.aiff            # Claude
~/Applications/Vaani.app/Contents/MacOS/Vaani --render-preview /tmp/pill.png           # pill design sheet
```

Live pill demo on screen (no mic, no network): `Vaani --demo`

Regenerate the app icon (Sound Lotus): `swift tools/make-icon.swift`

Logs: `~/Library/Logs/Vaani.log` (no tokens, no dictated text). It keeps only the newest 200 lines, trimmed at launch
and once a day, so it stays a few KB.

## License

MIT. See [LICENSE](LICENSE).
