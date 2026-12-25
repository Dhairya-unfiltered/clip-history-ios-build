# Clip History for iPhone

Clip History is a small, local-only iOS custom keyboard. It has no letter keys: it shows copied text, and tapping an item inserts that text into the active field.

## What works

- When the Clip History keyboard appears, it reads the current text clipboard and adds it to the top of the list.
- While the keyboard remains open, it also listens for clipboard changes.
- The **Paste** control is a user-initiated fallback that captures the current clipboard without iOS's programmatic-paste alert.
- Tapping a history row inserts its full text at the cursor.
- Swipe a row left to delete it, or use the trash button to clear the list.
- Up to 100 distinct text entries are stored in the keyboard extension's private on-device storage.
- There is no account, analytics, network request, cloud sync, or server.

## iOS limits that cannot be bypassed

iOS does not launch third-party apps when another app copies something. When an ordinary app goes to the background, iOS suspends it. Consequently, Clip History cannot collect every intermediate copy while its keyboard is closed. If you copy A, then B, then C before opening Clip History, only C is still in the system clipboard and only C can be captured.

Picture in Picture is a video-playback feature, not a supported continuous clipboard-monitoring mode, so this project does not use a fake PiP session.

The keyboard requires **Allow Full Access** because Apple restricts `UIPasteboard` access for keyboard extensions without it. Despite the setting's broad warning, this keyboard contains no networking code and stores its history only in its own local extension container.

Custom keyboards are unavailable in password fields, phone-pad fields, and apps that explicitly disable third-party keyboards.

## Build and install from Windows for free

Follow [INSTALL-WINDOWS.md](INSTALL-WINDOWS.md). The repository includes a GitHub Actions workflow that builds an unsigned IPA on a macOS runner; Sideloadly on Windows signs it with your free Apple account and installs it on your own iPhone.

Free Apple provisioning expires after seven days. Sideloadly can refresh the same installation automatically over Wi-Fi, preserving its local data.

## Project layout

- `ClipboardHistoryApp/` — tiny containing app with setup instructions and a test field.
- `KeyboardExtension/` — keyboard UI, clipboard capture, local history, insertion, and deletion.
- `project.yml` — XcodeGen project definition.
- `.github/workflows/build-ios.yml` — reproducible unsigned IPA build.
- `scripts/build-unsigned-ipa.sh` — build/package script used by the workflow.

## Build on a Mac instead

Install Xcode and XcodeGen, then run:

```sh
xcodegen generate
open ClipboardHistory.xcodeproj
```

Choose your Personal Team for both targets, connect your iPhone, and run the `ClipboardHistory` scheme. A free Personal Team still requires re-provisioning every seven days.

