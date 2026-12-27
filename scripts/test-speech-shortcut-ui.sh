#!/usr/bin/env bash
# Disposable simulator checkout only. No production code edits or provider calls.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
from pathlib import Path
p=Path("ClipboardHistoryApp/ClipboardHistoryApp.swift")
p.write_text("import UIKit\n"+p.read_text())
p=Path("scripts/test-keyboard-ui.sh")
s=p.read_text()
needle="        }.padding()\n    }\n}\n'''"
assert needle in s
s=s.replace(needle,'''        }.padding().onAppear {
            let key = "synthetic-shortcut-fixture-not-real"
            precondition(SarvamKeyStore.save(key))
            UIPasteboard.general.string = "fixture-sentinel-clipboard"
            let count = UIPasteboard.general.changeCount
            precondition(SpeechShortcutSync.send([SpeechShortcut(trigger: "email", value: "fixture@example.invalid")]))
            precondition(UIPasteboard.general.changeCount == count)
        }
    }
}
\x27\x27\x27''',1)
# Fixture signing uses two distinct private access groups and same test Team ID.
marker="p.write_text(src)\\nPY"
assert marker in s
s=s.replace(marker,"# Simulator-only ad hoc entitlements: distinct private Keychain access groups.\n# A build with signing disabled has no app identifier and cannot exercise Keychain.\nimport plistlib\nfor path, bundle in [\n    (\"build/keyboard-ui/QAApp.entitlements\", \"local.clipboardhistory.app\"),\n    (\"build/keyboard-ui/QAKeyboard.entitlements\", \"local.clipboardhistory.app.keyboard\"),\n]:\n    app_id = \"QA12345678.\" + bundle\n    with open(path, \"wb\") as f:\n        plistlib.dump({\"application-identifier\": app_id,\n                       \"keychain-access-groups\": [app_id]}, f)\n    line = \"        PRODUCT_BUNDLE_IDENTIFIER: \" + bundle + \"\\n\"\n    assert src.count(line) == 1\n    src = src.replace(line, line + \"        CODE_SIGN_ENTITLEMENTS: \" + path + \"\\n\", 1)\n"+marker,1)
s=s.replace("CODE_SIGNING_ALLOWED=NO test","CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- test")
p.write_text(s)
p=Path("KeyboardExtension/KeyboardViewController.swift")
s=p.read_text()
marker="        super.viewDidLoad()"
assert marker in s
s=s.replace(marker,marker+'\n        precondition(SarvamKeyStore.save("synthetic-shortcut-fixture-not-real"))',1)
needle='if SpeechShortcutSync.receive() { self?.showFailure("Speech shortcuts imported.") }'
assert needle in s
s=s.replace(needle,'''let clipboardCount = UIPasteboard.general.changeCount
                if SpeechShortcutSync.receive() {
                    precondition(SpeechShortcutRules.expand("use email", shortcuts: SpeechShortcutStore.load() ?? []) == "use fixture@example.invalid")
                    precondition(UIPasteboard.general.changeCount == clipboardCount)
                    self?.showFailure("Speech shortcuts imported.")
                }''',1)
p.write_text(s)
p=Path("Tests/KeyboardStartupUITests.swift")
s=p.read_text()
needle='        screenshot("Custom keyboard initial")'
assert needle in s
s=s.replace(needle,needle+'''
        // The containing app wrote a private named board. This is a distinct
        // extension process; no shared app-group entitlements in unsigned test.
        guard let toolbar = rect("Paste") else { XCTFail("Paste toolbar missing"); return }
        point(app,0.50,toolbar.midY+36/app.frame.height).press(forDuration:0.8)
        let importItem = button(app,"Import speech shortcuts")
        XCTAssertTrue(importItem.waitForExistence(timeout:5) || rect("Import speech shortcuts") != nil,"Speech shortcut import settings unavailable")
        tapKey(app,"Import speech shortcuts"){ self.rect("Import speech shortcuts").map { self.point(app,$0.midX,$0.midY) } }
        let imported = app.staticTexts["Speech shortcuts imported."]
        XCTAssertTrue(imported.waitForExistence(timeout:4) || rect("Speech shortcuts imported") != nil,"Separate app/keyboard named board did not transfer")
        print("CLIPHISTORY_SHORTCUT_SYNC_PASS private named board across actual extension; ordinary clipboard preserved")
        tapKey(app,"ABC"){ self.rect("ABC").map { self.point(app,$0.midX,$0.midY) } }
''',1)
p.write_text(s)
PY
bash scripts/test-keyboard-ui.sh
