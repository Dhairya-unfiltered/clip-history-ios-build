#!/usr/bin/env bash
# Disposable simulator only; never alter installed app/user preferences on physical devices.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/keyboard-ui
# Add a test-only text host and UI-test target to the generated workspace.
# These edits occur only in this CI checkout; production source is unchanged.
python3 - <<'PY'
from pathlib import Path
p=Path("ClipboardHistoryApp/ClipboardHistoryApp.swift")
src=p.read_text()
assert 'ContentView()' in src, "Expected app entry point not found"
src=src.replace('ContentView()', '''if ProcessInfo.processInfo.arguments.contains("--local-sync-ui-smoke") {
                KeyboardQALocalSyncHost()
            } else if ProcessInfo.processInfo.arguments.contains("--keyboard-ui-smoke") {
                KeyboardQATextHost()
            } else {
                ContentView()
            }''',1)
src+='''
import UIKit
private struct KeyboardQATextHost: View {
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Keyboard UI test").font(.headline)
            TextField("Type here", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(false)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("qa-editor")
            Spacer()
        }.padding()
    }
}

private final class KeyboardQALocalSyncState: ObservableObject {
    @Published var status = "Not paired"
    @Published var shortcutStatus = "Shortcuts not received"
    private let server = LocalClipSyncServer()
    private var pending = FloatingCaptureBatch()
    private let saved: FloatingCaptureStore = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qa-sync-\\(UUID())")
        return FloatingCaptureStore(defaults: UserDefaults(suiteName: "qa-sync-\\(UUID())")!,
                                    fileURL: root.appendingPathComponent("pending.json"))
    }()
    func preparePairing() {
        guard let key = LocalClipSyncKeyStore.random() else { status = "Pair key failed"; return }
        guard LocalClipSyncKeyStore.save(key), LocalClipSyncKeyStore.load() == key else {
            status = "App private Keychain unavailable"; return
        }
        server.start(pair: key, pending: { [weak self] in
            Array((self?.pending.items ?? []).reversed())
        }, acknowledge: { [weak self] clips in
            guard let self else { return false }
            if clips.isEmpty { return true }
            do {
                let next = self.pending.acknowledging(clips)
                try self.saved.save(next)
                self.pending = next
                let isC = UIPasteboard.general.string == "QA-Sync-C"
                if next.items.isEmpty {
                    self.status = isC ? "ACK 3; clipboard C intact" : "ACK 3; clipboard changed"
                } else { self.status = "Partial ACK" }
                return true
            } catch { self.status = "Outbox save failed"; return false }
        }, shortcuts: {
            SpeechShortcutStore.snapshot()
        }, shortcutAcknowledged: { [weak self] id in
            if SpeechShortcutStore.snapshot()?.id == id { self?.shortcutStatus = "Shortcut durable ACK" }
        }, unavailable: { [weak self] in self?.status = "Loopback unavailable" })
        guard SpeechShortcutStore.save([SpeechShortcut(trigger: "qa email", value: "qa@example.invalid")]) else { status = "Shortcut save failed"; return }
        let token = LocalClipPairing.encode(key)
        UIPasteboard.general.setItems([["public.utf8-plain-text": token]], options: [
            .localOnly: true, .expirationDate: Date().addingTimeInterval(120)
        ])
        status = UIPasteboard.general.string == token ? "Pairing copied" : "Pairing clipboard write failed"
    }
    func captureABC() {
        do {
            var next = FloatingCaptureBatch()
            let start = Date()
            for (i, text) in ["QA-Sync-A", "QA-Sync-B", "QA-Sync-C"].enumerated() {
                UIPasteboard.general.string = text
                next = try next.capturing(text, at: start.addingTimeInterval(Double(i)))
                try saved.save(next)
            }
            pending = next
            status = "Pending 3"
        } catch { status = "Capture save failed" }
    }
    deinit { server.stop() }
}

private struct KeyboardQALocalSyncHost: View {
    @StateObject private var state = KeyboardQALocalSyncState()
    @State private var text = ""
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.status).accessibilityIdentifier("qa-sync-status")
            Text(state.shortcutStatus).accessibilityIdentifier("qa-shortcut-status")
            Button("Prepare pairing") { focused = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { state.preparePairing() } }.accessibilityIdentifier("qa-sync-pair")
            Button("Copy A B C") {
                focused = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { state.captureABC() }
            }.accessibilityIdentifier("qa-sync-copies")
            TextField("Type here", text: $text)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(false)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("qa-editor")
            Text(text.isEmpty ? "Host empty" : "Host text: " + text).font(.caption).accessibilityIdentifier("qa-host-value")
            Spacer()
        }.padding()
    }
}
'''
p.write_text(src)
# Test-only verify the actual extension's read-back and expansion before ACK.
p=Path("KeyboardExtension/KeyboardViewController.swift")
src=p.read_text()
marker="done(SpeechShortcutStore.importSnapshot(snapshot))"
assert src.count(marker)==1
src=src.replace(marker, '''let imported = SpeechShortcutStore.importSnapshot(snapshot)
                let verified = SpeechShortcutStore.load().flatMap {
                    SpeechShortcutRules.expand("qa email, literal qa email", shortcuts: $0)
                } == "qa@example.invalid, qa email"
                done(imported && verified)''',1)
p.write_text(src)
p=Path("project.yml")
src=p.read_text()
marker="\nschemes:"
assert marker in src
test_target="""
  ClipboardHistoryStartupUITests:
    type: bundle.ui-testing
    platform: iOS
    sources:
      - path: Tests/KeyboardStartupUITests.swift
    dependencies:
      - target: ClipboardHistory
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: local.clipboardhistory.startup-ui-tests
        GENERATE_INFOPLIST_FILE: YES
        TEST_TARGET_NAME: ClipboardHistory
        SUPPORTS_MACCATALYST: NO
"""
src=src.replace(marker,"\n"+test_target+marker,1)
src+="""
  ClipboardHistoryStartupUITests:
    build:
      targets:
        ClipboardHistory: all
        ClipboardHistoryKeyboard: all
        ClipboardHistoryStartupUITests: [test]
    test:
      config: Debug
      targets:
        - ClipboardHistoryStartupUITests
"""
# Simulator-only ad hoc entitlements: distinct private Keychain access groups.
# A build with signing disabled has no app identifier and cannot exercise Keychain.
import plistlib
for path, bundle in [
    ("build/keyboard-ui/QAApp.entitlements", "local.clipboardhistory.app"),
    ("build/keyboard-ui/QAKeyboard.entitlements", "local.clipboardhistory.app.keyboard"),
]:
    app_id = "QA12345678." + bundle
    with open(path, "wb") as f:
        plistlib.dump({"application-identifier": app_id,
                       "keychain-access-groups": [app_id]}, f)
    line = "        PRODUCT_BUNDLE_IDENTIFIER: " + bundle + "\n"
    assert src.count(line) == 1
    src = src.replace(line, line + "        CODE_SIGN_ENTITLEMENTS: " + path + "\n", 1)
p.write_text(src)
PY
xcodegen generate

# Apple simulator selection, no physical device access.
xcodebuild -version
xcrun simctl list runtimes
xcrun simctl list devices available -j > build/keyboard-ui/devices.json
udid="$(python3 - <<'PY'
import json,re
d=json.load(open('build/keyboard-ui/devices.json'))['devices']
options=[]
for runtime,devices in d.items():
    if 'iOS-' not in runtime: continue
    version=tuple(map(int,runtime.partition('iOS-')[2].split('-')))
    for dev in devices:
        name=dev['name']
        if not dev.get('isAvailable',True) or not name.startswith("iPhone"): continue
        preference=3 if name=='iPhone 15 Pro' else 2 if re.match(r'iPhone \d+ Pro$',name) else 1
        options.append((version,preference,name,dev['udid']))
if not options: raise SystemExit("No available iPhone simulator")
print(max(options)[3])
PY
)"
echo "Using simulator $udid"
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false
xcrun simctl boot "$udid" || true
xcrun simctl bootstatus "$udid" -b
# Official headless system keyboard integration approach documented by Ortholinear.
xcrun simctl spawn "$udid" defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool NO
xcrun simctl spawn "$udid" defaults write NSGlobalDomain AppleLanguages -array en
xcrun simctl spawn "$udid" defaults write NSGlobalDomain AppleLocale -string en_US
xcrun simctl ui "$udid" appearance light
xcrun simctl spawn "$udid" log stream --level info --style compact --predicate 'process == "ClipboardHistoryKeyboard" OR eventMessage CONTAINS[c] "ClipboardHistoryKeyboard" OR eventMessage CONTAINS[c] "local.clipboardhistory.app.keyboard"' > build/keyboard-ui/extension-live.log 2>&1 &
logpid=$!
cleanup() {
  kill "$logpid" 2>/dev/null || true
  xcrun simctl io "$udid" screenshot build/keyboard-ui/final-screen.png || true
  xcrun simctl spawn "$udid" log show --last 10m --style compact --predicate 'process == "ClipboardHistoryKeyboard" OR eventMessage CONTAINS[c] "ClipboardHistoryKeyboard" OR eventMessage CONTAINS[c] "local.clipboardhistory.app.keyboard"' > build/keyboard-ui/extension-history.log 2>&1 || true
  find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 2 -iname '*ClipboardHistory*' -type f -exec cp '{}' build/keyboard-ui/ \; 2>/dev/null || true
}
trap cleanup EXIT
set +e
xcodebuild -project ClipboardHistory.xcodeproj -scheme ClipboardHistoryStartupUITests \
  -destination "platform=iOS Simulator,id=$udid" -derivedDataPath build/keyboard-ui/DerivedData \
  -resultBundlePath build/keyboard-ui/KeyboardStartup.xcresult \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- -only-testing:ClipboardHistoryStartupUITests/KeyboardStartupUITests/testLocalSyncThroughInstalledKeyboard test 2>&1 | tee build/keyboard-ui/xcodebuild.log
code=${PIPESTATUS[0]}
set -e
if [ "$code" -ne 0 ]; then
  echo "Real keyboard simulator integration did not pass (xcodebuild $code)"
fi
exit "$code"
