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

## v1.5 preview (keep v1.4.1 IPA as fallback)

- In portrait and landscape on iPhone 15 Pro, open Notes, Messages, ChatGPT, Safari and WhatsApp. Keyboard fits system frame; host text field/composer remains usable. Rotate while typing and switch between letters, symbols, emoji, history.
- Copy and Paste stay visible left; mic and history clock on right; system dictation mic below the keyboard is suppressed. History and emoji have ABC; history clock toggles back to letters. Select/delete control only appears in history.
- Type `qual`, `kal`, `kem`, `jav` in an ordinary empty text field. Suggestions appear without automatic replacement. Tap each different suggestion. Set cursor inside a word, select text, move to other document while touching suggestion: no unwanted word replacement. Email, URL, phone, secure fields must not show predictive text.
- Type letters and symbols rapidly, hold backspace, drag cursor, use Shift/Caps Lock, select/paste/delete clips, search and insert emoji. No typing or history regression; don't use personal text.
- Install in airplane mode after IPA sideload. Open ClipHistory → Offline voice; grant microphone permission. Record a synthetic English phrase, stop, review transcript, Send to keyboard (replaces system clipboard with local-only temporary transfer). Open a dummy text field and tap Paste; verify exact reviewed text, second tap does not duplicate. Test expired transfer, overwriting clipboard with ordinary text, denied permission and cancel/interruption, plus Hinglish and Gujlish examples. Pure/mixed language quality and latency are device-test requirements, not inferred from compile.
- App and keyboard use the same fast bundled bilingual models inside local WebKit, warmed during recording. No large model is loaded during ordinary typing. Generic Whisper is no longer included in this IPA; unclear speech fails promptly.
- Learned words: type a distinctive Roman word twice as individual keyboard letters then a space in an ordinary field; it should rank in subsequent prefix completions. No record from clipboard/voice/URL/password/selected or midword edits. Tap Suggestions when the bar is empty to switch off learning or clear learned words; normal built-ins remain.
- Direct voice preview: enable Full Access, tap mic, grant system microphone permission. Speak, tap Stop; text can auto-insert only into unchanged document/cursor context. Cancel, switch keyboard/apps, or move focus during recording/processing; no stale text or active microphone should remain. Test airplane mode in each language. If keyboard memory or permission prevents transcription, use Offline voice in app and Send. Do not claim direct voice works on this phone until tested.
- Type a one-letter prefix with many matches or type a long candidate. The bar has exactly three equal slots, ranked learned/legacy personal → common → rarer. Long labels may truncate but never resize the keyboard, overflow, or push keys; accessibility labels retain the complete suggestion. Tap while the context changes: no stale completion.
- v1.5.1: top mic always starts microphone capture; prior app transcript is only inserted on explicit Paste. Dictation uses automatic language mode, no selector. Time short/mixed utterances on the actual phone, including a sentence switching Hindi/Gujarati/English. Validate the transcript itself, not only that the model returns text. Verify microphone indicator closes when leaving the keyboard.
- Take several ordinary 3–8 second clips in Indian English, Hinglish, and Gujlish, including English words in native-language phrases. Time Stop to visible result and compare the actual transcript against the intended speech. Switch languages on a meaningful pause in a longer clip. Verify ambiguous/no-speech clips never insert gibberish and normal typing remains responsive if a recognition request is cancelled. Actual phone performance is the release gate.
