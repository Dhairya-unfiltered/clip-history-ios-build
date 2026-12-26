# ClipHistory device regression checks

The build runs the actual clipboard engine, history store, snapshot identity logic, and emoji search through automated macOS Swift tests. These tests mock platform clipboard I/O and text insertion. They do not demonstrate iPhone behavior, host-app integration, permissions, or PiP. Do these on a real iPhone before release. Use synthetic text, not personal data.

| Check | Steps | Expected |
|---|---|---|
| Initial state | Open a text field with no selection; empty system clipboard if practical | Copy disabled, Paste enabled only if text/link metadata is present |
| Copy exact | Select `Alpha\n  β 🚀 END` in Notes; press Copy twice | Full selection copied, one history entry, same text; Copy stays available while valid selection remains |
| Current paste | Copy `LATEST` via another app; press Paste in Notes | Inserts LATEST at the cursor, not a history row |
| History reorder | Copy B, then A, open history, select B in host and Copy; then tap both visible rows | Each inserts the exact visible row, B moves to first without duplicates |
| Mid-tap update | While history is open, recopy a previous clip as another copy arrives; tap a visible clip | Never inserts a different row; if deleted/changed, prompts to select again |
| Long/Unicode | Copy hundreds of lines, newline, Gujarati, combining accents, spaces, emoji and links | Full supported text is preserved; host-app length limits may apply |
| Permission denied | Disable Allow Full Access or deny paste; try copy/paste | Buttons disabled without Full Access; no stale insertion, no false success, explicit retry works when permitted |
| Non-text | Copy image only; inspect paste control | No text inserted, no bogus history entry |
| Host apps | Notes, Messages, WhatsApp, Safari text input | Copy/paste/selection meet expectations for ordinary text fields; individual host-app or secure field restrictions apply |
| Delete | Swipe a row; select multiple rows, reorder/refresh, then delete | Only chosen identities disappear; other rows untouched |
| Relaunch | Copy several distinctive clips; close/reopen keyboard and reinstall with same Apple ID + bundle ID | Saved history remains (delete/uninstall may remove it) |
| Emoji | Search happy, namaste, custom shortcut; tap result | Actual selected emoji inserted; query stays local |
| Instant case change | Tap Shift repeatedly, type one capital letter, double-tap for Caps Lock, then turn it off | All letter labels and Shift icon change immediately with no fade, while typed case and key pop-up remain correct |
| Typing | Fast letters after shift, repeated backspace, drag space | No wrong case/duplicate keys; host position movement may be constrained |
| Floating capture | App off: copy 3 strings; start PiP, copy 4 new strings slowly; return | Only session copies after PiP starts shown. Transfer once, open keyboard before another copy; verify 4 clips |
| Rapid copying | Copy several items faster than polling interval | Capture may miss overwritten copies; do not promise system-wide listening |
| Transfer failure | Prepare batch, overwrite system clipboard before opening keyboard; retry Send | Batch remains available to resend before next session; no false claim that the keyboard imported it |

Use a clean test selection first. Never test with passwords or confidential clipboard text. iOS can disable third-party keyboards in secure fields and may restrict background capture.

## v1.6 Sarvam preview

- Normal keyboard layout and Shift, repeat backspace, cursor drag, copy/paste, suggestions, emoji, and history must retain behavior in portrait and landscape across Notes, Messages, ChatGPT, Safari and WhatsApp.
- Search an emoji then tap ABC once: returns to normal letters. Search Clear only shows with a non-empty query. Bounded grid pagination must not freeze.
- With a synthetic test key only, open setup, paste/save it, inspect history: exact matching prior stored clip is removed; other clips preserved; no key in learned words or host field. Test separate free-signing app and keyboard stores. Do not copy credentials while PiP capture is active.
- Real voice tests require the user's own key and available credits. In Notes, tap mic, wait for Listening, speak, tap ✓, and verify final Roman-script output inserts once at current unchanged cursor. Mixed English/Hindi/Gujarati can be tested only on a real network with consent. Cancel or change input during recording/processing: never insert stale text. Airplane mode, rejected key, exhausted credits and network failure must fail cleanly without automatic retries or alternate providers.
- App Voice uses the same Sarvam stream; explicit review/send/Paste remains for app fallback. Actual keyboard microphone and response latency need physical iPhone testing.

## Floating media safety (physical iPhone required)

- Start Hotstar/another video in its own PiP, including muted playback. Open ClipHistory and tap Start floating capture: if AVKit reports unavailable, keep the other window and show a retry message; never automatically activate compatibility playback.
- Start media audio in another app. Try ClipHistory Start; do not change or activate a nonmixable session or take over primary audio. Existing media must keep playing.
- Close all other playback, then explicit Start. If normal readiness is false, use the warned compatibility option only after closing other windows; verify it opens and stops without leaving a session active. A normal ready start must work without explicit audio activation.
- Start ClipHistory capture with media stopped, switch to a video app and start video. iOS permits only one PiP; never promise simultaneous PiP. If the OS interrupts or suspends the clipboard window, it stops/pauses, preserves the batch, and does not auto-resume or take back media. Clipboard/keyboard behavior remains available as before.
