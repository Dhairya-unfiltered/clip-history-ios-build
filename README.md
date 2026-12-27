# ClipHistory — v1.6.4

A normal iOS keyboard with clipboard history, emoji search, suggestions and optional floating capture. Clipboard, emoji, typing and learned word suggestions remain on device. No account or server is needed for these. Suggestions are tap-only; long-press the strip for learning settings.

Voice uses Sarvam Dictate only (internet and personal user API credits required). No offline model assets or downloads. Enter/paste your own key in the private Keychain setup once, and grant microphone permission. Free-signed app and keyboard storage may be separate; enter the key in each interface you use. Keep PiP capture off during setup. The exact stored key is filtered from that sandbox's history and matching clips are scrubbed on setup; no unrelated clips are removed. The clipboard itself is not cleared. Do not paste personal keys in ordinary text fields.

Tap the mic, wait for Listening, speak, then tap ✓. The live session supports up to 5 minutes and finishes automatically at the limit. Sarvam finalizes individual speech turns while you speak; the complete transcript inserts at the unchanged cursor. If a session is interrupted, already recognized text remains available for review and insertion. Cancel or changed focus cannot insert later. An uncertain destination requires explicit insertion. Cloud audio goes only to Sarvam after user action; no API key is embedded or logged, and no fallback provider is called.

- Read [Windows installation](INSTALL-WINDOWS.md) and [device QA](Tests/DEVICE-QA.md).
- [Sarvam Dictate docs](https://docs.sarvam.ai/api-reference/dictate/ws) and [pricing](https://docs.sarvam.ai/api/getting-started/pricing).
- Personal BYOK is for this user's installation; a distributed service should use a secured server-side credential, per Sarvam documentation.

## Automatic floating sync

Free-signed app and keyboard storage may be separate. Enable local sync once in the app, copy the pairing key, then open ClipHistory keyboard → History → Auto sync and paste the setup key there. After pairing, clips captured while PiP is running are imported automatically when the keyboard becomes available, without replacing the current system clipboard. The device-only local encrypted connection does not send clipboard data over the internet. Pending clips are retained until a durable acknowledgement. iOS can suspend PiP and rapid copies may occur between polls; manual Send remains a fallback. [Verification and physical-device QA](Tests/LOCAL-SYNC-QA.md).

## Speech shortcuts

Open Speech shortcuts in the app and add a trigger, such as `email`, and the exact text to insert. Dictate the trigger to expand it; say `literal email` to keep the word instead. Substitutions happen locally after Sarvam returns the transcript and never send shortcut values to Sarvam. For separate storage, pair once using Keyboard sync → Enable & copy pairing key, then keyboard History → Auto sync → Paste pairing key. Save shortcuts in the app and open the ClipHistory keyboard while the app or floating clipboard is active; the same authenticated device-only connection automatically updates the keyboard. The shortcut snapshot is independent of clip acknowledgements, never writes the ordinary clipboard, and requires no Sarvam key sharing. The app confirms the current revision after a durable keyboard acknowledgement.
