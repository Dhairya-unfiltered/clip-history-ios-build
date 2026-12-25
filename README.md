# ClipHistory — v1.5 preview

This branch adds compact keyboard layout, optional prefix suggestions, explicit personal dictionary import, and local speech recognition. Stable v1.4.1 remains on main until the preview is tested on iPhone. Both multilingual Whisper weights and the local WebAssembly engine are included in the IPA; no runtime model download, account, cloud recognition, or Apple Intelligence is required.

- Copy and Paste left, mic and history right. The suggestion strip inserts only the selected suffix; never autocorrects.
- Personal dictionary: edit words/phrases in the app, save, and explicitly Send and Import in keyboard for free signing. Paid App Group builds use a shared local container. No typed-text tracking.
- Voice: enable Full Access and grant microphone permission in the app. Tap the keyboard microphone to start an experimental visible recording session; select language when idle, stop to transcribe. No network requests, recording file or invisible listening in keyboard. The primary keyboard inference path runs the bundled tiny model in an isolated local WebKit WebAssembly process, leaving the keyboard responsive. A guarded native fallback runs only within available memory. If iOS denies this route, use Offline voice in the main app, review, Send, and tap keyboard mic to insert. English/Hindi/Gujarati code switching and physical-phone behavior require device validation.
- Models: [Whisper.cpp](https://github.com/ggml-org/whisper.cpp), small-q5_1 for foreground app and tiny-q5_1 for keyboard. ICU transliteration for Hinglish/Gujlish; accuracy not yet validated on natural mixed-language recordings.
- [Device QA](Tests/DEVICE-QA.md) and [Windows installation](INSTALL-WINDOWS.md).
