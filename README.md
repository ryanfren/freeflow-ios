# FreeFlow for iOS

A personal iOS port of [FreeFlow](https://github.com/zachlatta/freeflow), the open-source Mac dictation app. It is a custom keyboard: switch to it with the globe key and it starts listening straight away. Speak, tap the checkmark, and cleaned-up text is typed into whatever app you are in; the keyboard then switches back to your previous one. Audio and text go only to Groq, using your own API key. There is no FreeFlow server.

## What it does

- **Dictation:** records in the keyboard, transcribes with Groq `whisper-large-v3`, then cleans up with `openai/gpt-oss-20b` using FreeFlow's cleanup prompt. When Groq rate-limits a model it falls back to `qwen/qwen3.8-27b`, then `openai/gpt-oss-120b`, and to `whisper-large-v3-turbo` for transcription.
- **Nothing is lost:** audio is written to disk as you speak, before any network call. If transcription or cleanup fails, the keyboard offers Retry, and the app's History tab can retry or re-transcribe any saved recording.
- **Edit Mode:** select text, then dictate an instruction ("make this shorter"). The selection is replaced with the rewrite.
- **Voice macros:** a whole dictation that matches a saved phrase inserts that macro's text.
- **"Press enter":** ending a dictation with "press enter" sends Return after the text.
- **Preserve exact wording:** a setting that skips cleanup.
- **Translation:** start or end a dictation with "translate this to Spanish" to get that dictation back in Spanish, or set a language to translate everything into.
- **Custom vocabulary and cleanup prompt:** exact spellings for names and jargon, and your own cleanup instructions.
- **Languages:** pick the language you speak, or let Whisper detect it.
- **Context:** the text around the cursor is given to cleanup as a spelling and formatting reference.

Features deliberately left for later are listed in [V2.md](V2.md).

## How recording works

iOS keyboard extensions cannot use the microphone directly. FreeFlow records through a hidden 1×1 `WKWebView` inside the keyboard, whose page calls `getUserMedia` and streams 16 kHz PCM to native code. This technique appeared in November 2026 and Apple could close it in an iOS update.

If the microphone does not open, the keyboard offers **Record in app**. That opens FreeFlow, which records in the foreground. Swipe right along the bottom edge to go back, and the keyboard inserts the result when it reappears.

Recording stops when the keyboard is dismissed and at 5 minutes. By default the keyboard starts listening as soon as it appears and switches back to the previous keyboard once the text is inserted; both can be turned off in Settings. Long recordings are uploaded as a compressed AAC copy, while the saved original stays WAV.

## Build and install

Requirements: Xcode 26, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), an iPhone on iOS 26 or later.

1. Create `Config.local.xcconfig` next to `Config.xcconfig` with your own signing settings. It is git-ignored.

   ```
   DEVELOPMENT_TEAM = ABCDE12345
   BUNDLE_ID_PREFIX = com.yourname
   ```

   `DEVELOPMENT_TEAM` is your Apple developer team ID, and `BUNDLE_ID_PREFIX` must be unique to you.
2. Run `xcodegen` to generate `FreeFlow.xcodeproj`.
3. Open the project, pick your iPhone, and run the `FreeFlow` scheme.
4. In the app, follow the Setup checklist: add your Groq key, allow the microphone, then add the keyboard and turn on Allow Full Access in Settings.

With a free Apple developer account the build expires after 7 days. To renew, plug in the iPhone, unlock it, and run `./renew.sh`, which rebuilds with a fresh signing profile and reinstalls.

## Tests

```bash
xcodebuild test -project FreeFlow.xcodeproj -scheme FreeFlow \
  -destination 'platform=iOS Simulator,name=iPhone 14 Pro'
```

The tests use a scripted fake for Groq and synthetic audio. They cover the pipeline's failure and retry paths, but not the microphone or the keyboard UI, which need a real device.

## Layout

- `Shared/`: code compiled into both targets: Groq client, pipeline, prompts, history store, settings.
- `Keyboard/`: the keyboard extension, including the web microphone page in `Keyboard/Web/`.
- `App/`: setup, history, settings, and the fallback recorder.
- `Tests/`: unit tests.

## License and credits

MIT; see [LICENSE](LICENSE). This is an unofficial port and is not affiliated with the FreeFlow project.

It includes MIT-licensed code and prompts from:

- [FreeFlow](https://github.com/zachlatta/freeflow), © 2026 Zach Latta: prompts, transcript filtering, pipeline behaviour.
- [InPlace](https://github.com/plotarmordev/inplace-dictation-keyboard), © 2026 plotarmordev: the web microphone.
- [Hex](https://github.com/anomalyco/hex), © 2026 Christopher Langton: opening the containing app from a keyboard.
