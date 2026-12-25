import XCTest
import Vision
import UIKit

/// Runs the installed system keyboard in its real extension process, not an in-app preview.
/// Settings flow inspired by MIT Ortholinear/IntegrationTests/SystemExtensionTests.swift.
@MainActor final class KeyboardStartupUITests: XCTestCase {
    private let keyboardNamePredicate = NSPredicate(format: "label CONTAINS[c] 'Clip History' OR label CONTAINS[c] 'ClipHistory'")
    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    private func ocr() -> [(String, CGRect)] {
        let image = XCUIScreen.main.screenshot().image
        guard let cg = image.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: cg).perform([request]) } catch { return [] }
        return (request.results ?? []).compactMap { item in
            guard let candidate = item.topCandidates(1).first else { return nil }
            let r = item.boundingBox
            return (candidate.string, CGRect(x: r.minX, y: 1-r.maxY, width: r.width, height: r.height))
        }.filter { $0.1.midY > 0.50 }
    }
    private func rect(_ text: String) -> CGRect? {
        ocr().first { $0.0.replacingOccurrences(of: " ", with: "").localizedCaseInsensitiveContains(text.replacingOccurrences(of: " ", with: "")) }?.1
    }
    private func point(_ app: XCUIApplication, _ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }
    private func button(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
    }
    private func labelled(_ app: XCUIApplication, _ label: String) -> Bool {
        button(app,label).exists
    }
    private func alive(_ app: XCUIApplication, stage: String, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let clipboard = labelled(app, "Copy selected text") && labelled(app, "Paste at cursor") && labelled(app, "History")
            if clipboard { print("CLIPHISTORY ALIVE AX \(stage)"); return true }
            let words = ocr().map { $0.0.lowercased().replacingOccurrences(of:" ",with:"") }.joined(separator:" ")
            if words.contains("copy"), words.contains("paste"), words.contains("cliphistory") {
                print("CLIPHISTORY ALIVE OCR \(stage)"); return true
            }
            Thread.sleep(forTimeInterval: 0.20)
        } while Date() < deadline
        screenshot("FAILED-"+stage)
        print("CLIPHISTORY FAILURE \(stage) OCR \(ocr().map{$0.0}) \(app.debugDescription)")
        return false
    }
    private func enableKeyboard() {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        let addKey = settings.buttons["AddNewKeyboard"]
        if !addKey.waitForExistence(timeout: 2) {
            let general = settings.staticTexts["General"]
            XCTAssertTrue(general.waitForExistence(timeout: 12), settings.debugDescription)
            general.tap()
            let keyboard = settings.staticTexts["Keyboard"].firstMatch
            // An offscreen Settings row can report an invalid activation point.
            // Check its frame before tapping rather than asking isHittable.
            for _ in 0..<8 {
                if keyboard.exists {
                    let r=keyboard.frame
                    if !r.isEmpty && r.midY>100 && r.midY<settings.frame.height-60 { break }
                }
                settings.swipeUp()
            }
            XCTAssertTrue(keyboard.exists, settings.debugDescription)
            screenshot("General keyboard row")
            keyboard.tap()
            let keyboards = settings.cells.containing(.staticText, identifier: "Keyboards").firstMatch
            XCTAssertTrue(keyboards.waitForExistence(timeout: 6), settings.debugDescription)
            keyboards.tap()
        }
        let installed = settings.cells.containing(keyboardNamePredicate).firstMatch
        if !installed.exists {
            let add = addKey.exists ? addKey : settings.staticTexts.matching(NSPredicate(format:"label CONTAINS[c] 'Add New Keyboard'")).firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 6), settings.debugDescription)
            add.tap()
            let option = settings.staticTexts.matching(keyboardNamePredicate).firstMatch
            for _ in 0..<8 {
                if option.exists {
                    let r=option.frame
                    if !r.isEmpty && r.midY>100 && r.midY<settings.frame.height-60 { break }
                }
                settings.swipeUp()
            }
            XCTAssertTrue(option.waitForExistence(timeout: 8), settings.debugDescription)
            option.tap()
        }
        XCTAssertTrue(installed.waitForExistence(timeout: 8), settings.debugDescription)
        screenshot("Keyboard enabled")
        // Exercise the Full Access path where clipboard read/timer logic runs.
        installed.tap()
        let full = settings.switches.matching(NSPredicate(format: "label CONTAINS[c] 'Full Access'")).firstMatch
        guard full.waitForExistence(timeout: 6) else {
            screenshot("Full Access control missing")
            XCTFail("Cannot verify Full Access: \(settings.debugDescription)")
            return
        }
        if (full.value as? String) != "1" {
            // iOS exposes the entire row as a labelled Switch, with a separate
            // actual UISwitch at its trailing edge; tapping the row center
            // hits the label and does nothing.
            full.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            let sheet = settings.buttons.matching(NSPredicate(format: "label == 'Allow' OR label == 'Allow Full Access'")).allElementsBoundByIndex
                .first { $0.exists && $0.frame.midY > settings.frame.height*0.25 && $0.frame.midY < settings.frame.height*0.85 }
            let allow = settings.alerts.buttons["Allow"]
            let springboard = XCUIApplication(bundleIdentifier:"com.apple.springboard")
            let systemAllow = springboard.alerts.buttons["Allow"]
            if allow.waitForExistence(timeout:3) { allow.tap() }
            else if systemAllow.waitForExistence(timeout:2) { systemAllow.tap() }
            else if let sheet, sheet.label=="Allow" { sheet.tap() }
        }
        let accessOn=NSPredicate { _,_ in (full.value as? String)=="1" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:accessOn,object:nil)],timeout:5),.completed,settings.debugDescription)
        screenshot("Full Access enabled")
        print("CLIPHISTORY Settings enabled with Full Access")
    }
    private func selectKeyboard(_ app: XCUIApplication) {
        if alive(app,stage:"already-selected",timeout:1) { return }
        let globe = app.buttons.matching(NSPredicate(format:"label CONTAINS[c] 'Next keyboard' OR label CONTAINS[c] 'Switch keyboard'")).firstMatch
        if globe.waitForExistence(timeout:3) { globe.press(forDuration:1) }
        else { point(app,0.075,0.955).press(forDuration:1) }
        let option = app.staticTexts.matching(keyboardNamePredicate).firstMatch
        if option.waitForExistence(timeout:4) { option.tap() }
        else {
            screenshot("Globe chooser")
            if let box = rect("Clip History") { point(app,box.midX,box.midY).tap() }
            else { XCTFail("ClipHistory unavailable in system globe picker: \(app.debugDescription)") }
        }
    }
    private func tapKey(_ app: XCUIApplication, _ label: String, fallback: () -> XCUICoordinate?) {
        let key = button(app,label)
        if key.exists && key.isHittable { key.tap(); return }
        if let p = fallback() { p.tap(); return }
        screenshot("Key unavailable "+label)
        XCTFail("Could not tap installed-keyboard key: "+label+" \(app.debugDescription)")
    }
    private func typeKey(_ app: XCUIApplication, _ label: String, row: Int, x: CGFloat) {
        tapKey(app,label) {
            if let r = self.rect(label), r.width < 0.09 { return self.point(app,r.midX,r.midY) }
            guard let space = self.rect("ClipHistory"), let toolbar = self.rect("Paste") else { return nil }
            let rowStep = (space.midY-toolbar.midY-80/app.frame.height)/3
            return self.point(app,x,space.midY-CGFloat(3-row)*rowStep)
        }
    }
    private func expectText(_ editor:XCUIElement,_ expected:String, timeout:TimeInterval=8) {
        let predicate=NSPredicate{_,_ in (editor.value as? String)==expected}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:timeout),.completed,"Expected exact host value \(expected.debugDescription), got \(String(describing:editor.value))")
    }
    private func waitEnabled(_ element:XCUIElement, timeout:TimeInterval=8) {
        let predicate=NSPredicate{_,_ in element.exists && element.isEnabled}
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:timeout),.completed,"Expected enabled keyboard toolbar action \(element)")
    }
    private func allowPasteIfPrompted(_ app:XCUIApplication) {
        let consent=NSPredicate(format:"label CONTAINS[c] 'Allow Paste'")
        let host=app.alerts.buttons.matching(consent).firstMatch
        let springboard=XCUIApplication(bundleIdentifier:"com.apple.springboard")
        let system=springboard.alerts.buttons.matching(consent).firstMatch
        // Only in this disposable test simulator, approve the test fixture paste.
        if host.waitForExistence(timeout:1.2) { host.tap() }
        else if system.waitForExistence(timeout:1.2) { system.tap() }
    }
    private func pasteExact(_ app:XCUIApplication,editor:XCUIElement,expected:String) {
        let paste=button(app,"Paste at cursor")
        waitEnabled(paste)
        paste.tap()
        allowPasteIfPrompted(app)
        expectText(editor,expected)
    }
    private func historyClip(_ app:XCUIApplication,text:String) -> XCUIElement {
        let element=app.staticTexts.matching(NSPredicate(format:"label == %@",text)).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout:8),"History did not contain exact test fixture: \(text)")
        return element
    }
    func testInstalledKeyboardRemainsVisibleAndTypes() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-ui-smoke"]
        app.launch()
        XCUIDevice.shared.orientation = .portrait
        let editor = app.textFields["qa-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
        enableKeyboard()
        app.activate()
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
        editor.tap()
        selectKeyboard(app)
        XCTAssertTrue(alive(app,stage:"initial"))
        screenshot("Custom keyboard initial")
        Thread.sleep(forTimeInterval:6)
        XCTAssertTrue(alive(app,stage:"after-six-seconds",timeout:1),"Custom keyboard dropped out while idle")
        screenshot("Custom keyboard still visible after six seconds")
        // Verify normal keys and space use the real host's textDocumentProxy.
        XCTAssertTrue(labelled(app,"Emoji") || rect("ClipHistory") != nil,"Emoji controls and branding missing")
        typeKey(app,"q",row:0,x:0.055)
        tapKey(app,"Space"){ self.rect("ClipHistory").map{self.point(app,$0.midX,$0.midY)} }
        typeKey(app,"m",row:2,x:0.83)
        let value = editor.value as? String ?? ""
        XCTAssertEqual(value.lowercased(),"q m","Custom keyboard did not emit expected text")
        XCTAssertTrue(alive(app,stage:"after-typing"))
        tapKey(app,"Backspace"){ guard let space=self.rect("ClipHistory"),let bar=self.rect("Paste") else{return nil};return self.point(app,0.94,space.midY-(space.midY-bar.midY-80/app.frame.height)/3) }
        XCTAssertEqual((editor.value as? String ?? "").lowercased(),"q ")
        // History navigation opens actual extension panel, not the host UI.
        tapKey(app,"History"){ self.rect("Paste").map{self.point(app,0.94,$0.midY)} }
        let history = button(app,"Select clips")
        XCTAssertTrue(history.waitForExistence(timeout:3) || rect("Copy text to start your history") != nil || rect("ABC") != nil,"History panel did not open")
        screenshot("Actual history panel")
        tapKey(app,"History"){ self.rect("Paste").map{self.point(app,0.94,$0.midY)} }
        XCTAssertTrue(alive(app,stage:"after-history"))
        tapKey(app,"Emoji"){
            guard let mode=self.rect("123") else{return nil}
            return self.point(app,mode.midX+43/app.frame.width,mode.midY)
        }
        XCTAssertTrue(button(app,"Search emoji").waitForExistence(timeout:5) || rect("Search emoji") != nil,"Emoji panel did not open")
        screenshot("Actual emoji panel")
        Thread.sleep(forTimeInterval:5)
        XCTAssertTrue(button(app,"Search emoji").exists || rect("Search emoji") != nil,"Emoji panel disappeared")
        tapKey(app,"ABC"){ self.rect("ABC").map{self.point(app,$0.midX,$0.midY)} }
        XCTAssertTrue(alive(app,stage:"after-emoji"))
        typeKey(app,"a",row:1,x:0.075)
        XCTAssertEqual((editor.value as? String ?? "").lowercased(),"q a")
        screenshot("Final keyboard and host value")
        print("CLIPHISTORY_SYSTEM_EXTENSION_PASS actual keyboard remained visible, typed, deleted, history and emoji worked")
        // User specifically reported slow stationary space presses losing the space.
        let space=button(app,"Space")
        XCTAssertTrue(space.waitForExistence(timeout:3))
        space.press(forDuration:0.8)
        expectText(editor,"q a ")
        print("CLIPHISTORY_STATIONARY_SLOW_SPACE_PASS one space, no dropped or repeated character")

        // Select only a substring in a real host UITextField, then use the
        // custom keyboard's Copy and Paste actions, never host menu actions.
        app.buttons["qa-selection"].tap()
        let copy=button(app,"Copy selected text")
        waitEnabled(copy)
        copy.tap()
        Thread.sleep(forTimeInterval:0.5)
        app.buttons["qa-clear"].tap()
        pasteExact(app,editor:editor,expected:"MIDDLE")
        print("CLIPHISTORY_COPY_SELECTION_PASS only selected substring pasted")
        // Two separate clipboard snapshots; verify exact current paste then
        // both distinct rows, independently, in actual history panel.
        app.buttons["qa-clear"].tap()
        app.buttons["qa-alpha"].tap()
        pasteExact(app,editor:editor,expected:"alpha-first-01")
        app.buttons["qa-clear"].tap()
        app.buttons["qa-beta"].tap()
        pasteExact(app,editor:editor,expected:"beta-second-02")
        app.buttons["qa-clear"].tap()
        button(app,"History").tap()
        let alpha=historyClip(app,text:"alpha-first-01")
        let beta=historyClip(app,text:"beta-second-02")
        screenshot("Distinct real clipboard history entries")
        alpha.tap()
        expectText(editor,"alpha-first-01")
        app.buttons["qa-clear"].tap()
        Thread.sleep(forTimeInterval:0.4)
        beta.tap()
        expectText(editor,"beta-second-02")
        screenshot("Exact second history item inserted")
        print("CLIPHISTORY_EXACT_COPY_PASTE_HISTORY_PASS separate stable rows and current clipboard value matched verbatim")
    }
}
