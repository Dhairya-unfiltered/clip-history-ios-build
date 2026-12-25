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
src=src.replace('ContentView()', '''if ProcessInfo.processInfo.arguments.contains("--keyboard-ui-smoke") {
                KeyboardQATextHost()
            } else {
                ContentView()
            }''',1)
src+='''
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
'''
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
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test 2>&1 | tee build/keyboard-ui/xcodebuild.log
code=${PIPESTATUS[0]}
set -e
if [ "$code" -ne 0 ]; then
  echo "Real keyboard simulator integration did not pass (xcodebuild $code)"
fi
exit "$code"
