# VoxType

A minimal, reliable push-to-talk dictation app for macOS. Hold a key, speak,
release — the transcript is pasted into whatever app you were using.
Menu-bar only, one settings window, ~1,600 lines of Swift, no dependencies.

## How it works

- **Hold `` ` `` (backtick) to dictate.** Release to transcribe and paste.
  A quick tap still types a normal backtick, and Cmd+`` ` `` still cycles
  windows — only a *held* bare backtick records.
- A small **floating pill** shows recording / transcribing / result, so
  nothing fails silently.
- Transcription is ElevenLabs **Scribe v2** (batch upload; excellent
  multilingual accuracy, auto language detection).
- If auto-paste can't land (focus moved, permission missing), the transcript
  is **left on the clipboard** — press ⌘V. It's also in the menu under
  *Copy Last Transcript*.

## Setup

```sh
make cert     # once: creates the "VoxType Dev Signing" certificate
make install  # builds, signs, installs to /Applications, launches
```

First launch: grant **Accessibility** and **Microphone** when asked (the
Settings window shows live status for both), and paste your
[ElevenLabs API key](https://elevenlabs.io/app/settings/api-keys).

That's the whole setup — and because every build is signed with the same
certificate, **permissions survive rebuilds**. `make install` again after
any code change; the running copy is replaced in place.

## Why the signing certificate matters

macOS ties Accessibility/Microphone grants (and Keychain items) to the
app's code-signing identity. Ad-hoc signed builds get a new identity every
compile, which silently kills the hotkey and "loses" the API key after each
rebuild. A stable self-signed certificate fixes that class of problem
permanently. The cert lives in your login keychain; nothing leaves your
machine.

## Design rules

- One transcription pipeline (record → upload → paste). No websockets.
- Every phase has a timeout; the app can never wedge in "Transcribing…".
- Every failure is visible (HUD + menu bar) and never destroys a
  transcript.
- One install location (`/Applications/VoxType.app`), one build path,
  newest launch wins — stale copies terminate themselves.

## Layout

```
VoxType/App       bootstrap, delegate, Info.plist, entitlements
VoxType/Core      DictationController (state machine), AudioRecorder,
                  HotkeyManager, ScribeClient, TextPaster, AppSettings
VoxType/UI        menu bar, settings window, recording HUD
VoxType/Support   identity constants, key codes, permissions
```
