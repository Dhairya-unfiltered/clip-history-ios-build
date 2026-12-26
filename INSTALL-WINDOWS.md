# Free Windows-to-iPhone installation

There are two separate jobs: build the iOS binary on a free macOS runner, then sign/install it from Windows. Apple does not provide Xcode or the iOS SDK for Windows.

## 1. Build the IPA with GitHub Actions

1. Open your existing GitHub repository (no change to its visibility is needed).
2. Open its **Actions** tab. Select **Build iOS IPA**, choose **Run workflow** for the branch you want, and wait for the green check. Private repositories use your account's available hosted-runner minutes.
3. Open that completed run. Under **Artifacts**, download **ClipboardHistory-IPA** and extract it. The result is `ClipboardHistory-unsigned.ipa`.

The workflow builds source only. It contains no Apple credentials and produces an unsigned package specifically so the next step can sign it for your iPhone.

## 2. Sign and install it with Sideloadly

1. From the official [Sideloadly site](https://sideloadly.io/), install Sideloadly for Windows.
2. Install Apple's direct-download (web) versions of iTunes and iCloud if Sideloadly asks for them. The Microsoft Store versions are not compatible with its documented Windows setup.
3. Connect the unlocked iPhone by USB and tap **Trust** on the phone.
4. Open Sideloadly and drag `ClipboardHistory-unsigned.ipa` into it.
5. Select your iPhone, enter your Apple Account email, enable Sideloadly's automatic refresh option, and start the sideload. Apple requires the account only to create a free personal development signature; Clip History itself has no sign-in.
6. If prompted on iPhone, trust the developer under **Settings > General > VPN & Device Management**.
7. On iOS 16 or later, enable **Settings > Privacy & Security > Developer Mode** and follow the restart prompt.

Do not delete the app when refreshing it. Install/refresh with the same Apple Account and bundle ID so iOS updates the existing app and keeps the keyboard's local history.

## 3. Enable the keyboard

1. Open **Clip History** once and tap **Open Settings**, or go to **Settings > General > Keyboard > Keyboards**.
2. Tap **Add New Keyboard**, then choose **Clip History**.
3. Tap **Clip History** again and turn on **Allow Full Access**. This is required for an iOS keyboard extension to access the system clipboard.
4. Copy some text.
5. Open any ordinary text field, press and hold the globe key, and select **Clip History**.
6. Approve the iOS paste prompt if it appears. The current copied text becomes the first row. Tap the row to insert it.

The keyboard toolbar includes Copy, Paste, microphone and clock/history controls. **Paste** is ClipHistory's own text button: it reads the current system clipboard and inserts text at the cursor. It is not a permission-bypassing Apple paste control; iOS may ask for paste permission. **Copy** copies selected host text. The suggestions above the letters are tap-to-complete, not autocorrect. Emoji is next to 123 in the bottom row; search and custom aliases are available. System keyboard clicks follow iPhone Settings → Sounds & Haptics → Keyboard Feedback. Long-press backspace to repeat; long-press space and drag to move the cursor. In History, select multiple clips and tap Delete, or swipe a row to remove it.

For voice, open ClipHistory → Voice and grant microphone permission. Tap the keyboard microphone, paste your personal Sarvam API key in the private setup if needed, and confirm saving. Keep floating capture off while copying/pasting credentials. On free signing the app and keyboard can have separate Keychain storage. Voice needs internet and uses your Sarvam credits; there are no offline model downloads. Tap ✓ to finish and insert at an unchanged cursor, or × to cancel. Credential errors let you update the key, while transient errors offer retry. The app Voice screen also supports recording, reviewing and sending text. Tap Paste in the keyboard to insert a sent transcript.

## Floating capture and shared history

Open Clip History and tap the PiP icon in Floating capture. Copy text or links in other apps. The display shows the count, not private clipboard content. iOS can limit background clipboard access or suspend the process; PiP does not guarantee recording every copy, especially very fast copies. Stop the floating window when finished. A floating batch holds at most 100 clips, 256 KB per clip, 2 MB of text and 8 MB of encoded data. If a new clip would exceed the limit or cannot be saved safely, capture pauses without truncating it or discarding previously saved clips. Send or remove existing clips, then resume and copy again. An unreadable older batch is preserved until you explicitly clear it.

The unsigned IPA keeps the existing free-signing workflow: app and keyboard have separate sandboxes. The app's Send to keyboard action transfers the current floating-session clips and emoji shortcuts using the local system clipboard; open the Clip History keyboard to import. In the keyboard's clock/history panel, swipe a row left to delete a saved clip. The main app captures only during a floating PiP session; it does not display or continuously mirror keyboard history. This replaces the clipboard and expires in ten minutes. A prepared free-signing transfer does not prove the keyboard imported it: the saved floating batch remains until you explicitly clear it or remove its clips. Verify the import before clearing. A confirmed shared-container transfer may start a fresh batch next time. To obtain automatic shared history, both targets must be signed with compatible App Groups entitlements (see project-shared.yml). Free personal-team signing may not support this capability. No private APIs or bypasses are used.

## Free-signing limits

- Apple free provisioning lasts seven days. Keep the Windows PC and iPhone on the same Wi-Fi with Sideloadly's daemon running so it can refresh before expiry.
- A free Apple Account permits only a small number of simultaneously sideloaded apps and up to ten active App IDs. This app uses two App IDs: one for the containing app and one for the keyboard extension.
- Rebuilding the IPA is not needed every week; re-sign/refresh the same IPA.

## If something fails

- **Keyboard is not listed:** launch Clip History once, restart the iPhone, then return to Add New Keyboard.
- **No clipboard entry appears:** confirm Allow Full Access is on; then check the system paste permission.
- **App no longer opens after a week:** open Sideloadly and refresh/reinstall the same IPA with the same Apple Account without deleting it first.
- **Sideloadly does not see the phone:** unlock it, reconnect USB, open iTunes, and confirm the Trust prompt.
- **GitHub build is red:** open the failed step and keep its log; it will contain the compiler error needed for diagnosis.

