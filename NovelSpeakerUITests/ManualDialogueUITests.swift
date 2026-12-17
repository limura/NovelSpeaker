import XCTest
import UIKit

final class ManualDialogueUITests: XCTestCase {
    func testAssignedVoicePositionsArtworkPickerOnceAndAllGroupsRemainAvailable() {
        continueAfterFailure=false
        let app=launch(["-ManualDialoguePeopleEditing","-AppleLanguages","(ja)","-AppleLocale","ja_JP"])
        app.buttons["人物・声"].tap()
        let table=app.tables["ManualDialoguePeople"]
        func open(_ name:String) {
            let row=table.cells.containing(.staticText,identifier:name).firstMatch
            let icon=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
            XCTAssertTrue(icon.waitForExistence(timeout:5));icon.tap();app.buttons["DialogueAvatarChooseArtwork"].tap()
        }
        func heading(_ group:String)->XCUIElement {app.staticTexts["DialogueAvatarGroup-"+group]}
        func check(_ group:String) {
            let list=app.scrollViews["DialogueAvatarArtworkList"]
            XCTAssertTrue(list.waitForExistence(timeout:5))
            let target=heading(group)
            let top=NSPredicate { _,_ in
                guard target.exists,target.isHittable,target.frame.minY >= list.frame.minY-4 else{return false}
                // On a wide screen the remaining rows may be shorter than the
                // viewport, so scrollTo is clamped at the bottom naturally.
                return list.frame.width > 650 ? target.frame.maxY <= list.frame.maxY : target.frame.minY <= list.frame.minY+110
            }
            let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:top,object:nil)],timeout:5)
            let shot=XCTAttachment(screenshot:app.screenshot());shot.name="Artwork initial group \(group)";shot.lifetime = .keepAlways;self.add(shot)
            XCTAssertEqual(result,.completed,"Expected initial group \(group)")
        }
        func close() {app.buttons["DialogueAvatarArtworkCancel"].tap();app.buttons["DialogueAvatarCancel"].tap()}
        open("男性声検証");check("male")
        let list=app.scrollViews["DialogueAvatarArtworkList"]
        for _ in 0..<6 where !heading("female").isHittable {list.swipeDown()}
        XCTAssertTrue(heading("female").isHittable)
        close();open("男性声検証");check("male");close()
        open("女性声検証");check("female");close()
        open("中性声検証");check("user");close()
        open("未設定声検証");check("user");close()
    }
    func testPeopleBulkSelectionCancelBackAndConfirmedDeletion() {
        continueAfterFailure=false
        let app=launch(["-ManualDialoguePeopleEditing","-AppleLanguages","(ja)","-AppleLocale","ja_JP"])
        app.buttons["人物・声"].tap()
        let table=app.tables["ManualDialoguePeople"]
        let add=app.buttons["ManualPeopleAdd"],edit=app.buttons["ManualPeopleEdit"],remove=app.buttons["ManualPeopleDelete"]
        XCTAssertTrue(add.isHittable); XCTAssertTrue(edit.isHittable); XCTAssertTrue(app.buttons["ManualPeopleAI"].isHittable)
        let normalShot=XCTAttachment(screenshot:app.screenshot());normalShot.name="People compact navigation";normalShot.lifetime = .keepAlways;self.add(normalShot)
        add.tap();XCTAssertTrue(app.textFields["ManualDialoguePersonName"].waitForExistence(timeout:5));app.alerts.buttons["キャンセル"].tap()
        func select(_ id:String) {let row=table.descendants(matching:.any)["ManualPersonSelect-people-fixture-"+id];XCTAssertTrue(row.waitForExistence(timeout:5));row.tap()}
        edit.tap(); XCTAssertTrue(remove.waitForExistence(timeout:5));XCTAssertFalse(remove.isEnabled);XCTAssertEqual(edit.label,"完了")
        select("male");select("female");XCTAssertTrue(remove.isEnabled);XCTAssertTrue(remove.label.contains("2"))
        let editingShot=XCTAttachment(screenshot:app.screenshot());editingShot.name="People two selected";editingShot.lifetime = .keepAlways;self.add(editingShot)
        remove.tap();let alert=app.alerts["選んだ人物を削除しますか？"];XCTAssertTrue(alert.waitForExistence(timeout:5));XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","3")).firstMatch.exists)
        alert.buttons["キャンセル"].tap();XCTAssertTrue(remove.label.contains("2"));select("female");XCTAssertTrue(remove.label.contains("1"))
        edit.tap();XCTAssertTrue(add.isHittable);XCTAssertTrue(table.staticTexts["男性声検証"].exists)
        edit.tap();select("male");back(app);app.buttons["人物・声"].tap();XCTAssertTrue(add.isHittable)
        edit.tap();select("male");select("female");remove.tap();XCTAssertTrue(alert.waitForExistence(timeout:5));alert.buttons["削除する"].tap()
        XCTAssertTrue(add.waitForExistence(timeout:5));XCTAssertFalse(table.staticTexts["男性声検証"].exists);XCTAssertFalse(table.staticTexts["女性声検証"].exists)
        XCTAssertTrue(table.staticTexts["中性声検証"].exists);XCTAssertTrue(table.staticTexts["未設定声検証"].exists)
        back(app);XCTAssertTrue(quote(app,0).label.contains("未割り当て"));XCTAssertTrue(quote(app,1).label.contains("未割り当て"));XCTAssertTrue(quote(app,2).label.contains("中性声検証"))
    }
    func testPeoplePlusCreatesCharacter() {
        let app=launch(["-ManualDialoguePeopleEditing","-AppleLanguages","(ja)","-AppleLocale","ja_JP"])
        app.buttons["人物・声"].tap();app.buttons["ManualPeopleAdd"].tap()
        let field=app.textFields["ManualDialoguePersonName"];XCTAssertTrue(field.waitForExistence(timeout:5));field.tap()
        if app.keys["ABC"].exists {app.keys["ABC"].tap()}
        field.typeText("Fixture Added");XCTAssertEqual(field.value as? String,"Fixture Added");savePersonAlert(app)
        XCTAssertTrue(app.tables["ManualDialoguePeople"].staticTexts["Fixture Added"].waitForExistence(timeout:5))
    }
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-UITestingAllowRotation"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout: 20))
        return app
    }
    private func quote(_ app: XCUIApplication, _ index: Int) -> XCUIElement { app.buttons["ManualDialogueCandidate-\(index)"] }
    private func back(_ app: XCUIApplication) { app.navigationBars.buttons.element(boundBy: 0).tap() }
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        // Wait for the sheet/label crossfade and system rotation before recording evidence.
        Thread.sleep(forTimeInterval: 1)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
    private func openVisibleLabels(_ app:XCUIApplication) {
        XCTAssertTrue(app.buttons["ManualDialogueReselectRecent"].waitForExistence(timeout:3))
    }
    private func addPerson(_ app: XCUIApplication, _ name: String) {
        app.buttons["人物・声"].tap(); app.buttons["ManualPeopleAdd"].tap()
        let field = app.textFields["ManualDialoguePersonName"]
        XCTAssertTrue(field.waitForExistence(timeout: 3)); field.tap()
        if name.unicodeScalars.allSatisfy({$0.isASCII}),app.keys["ABC"].exists {app.keys["ABC"].tap()}
        field.typeText(name)
        savePersonAlert(app)
        XCTAssertTrue(app.tables["ManualDialoguePeople"].staticTexts[name].waitForExistence(timeout: 3))
    }
    private func savePersonAlert(_ app:XCUIApplication) {
        let save=app.alerts.buttons["保存"]
        save.tap()
        // The iOS simulator's composing keyboard can consume the first tap
        // without dismissing the alert. Retry only if it is still present.
        if !save.waitForNonExistence(timeout:2) {save.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).tap()}
        XCTAssertTrue(save.waitForNonExistence(timeout:5))
    }
    func testManualAssignmentPersistsAndSelectionClearKeepsSavedAssignments() throws {
        let app = launch()
        addPerson(app, "人物A")
        app.tables.staticTexts["人物A"].tap()
        XCTAssertFalse(app.cells["SharedSpeaker-検証用Irodori非対応"].exists)
        app.cells["SharedSpeaker-検証用システム音声"].tap()
        XCTAssertTrue(app.cells["SharedSpeaker-検証用システム音声"].waitForNonExistence(timeout: 5)); back(app)
        quote(app, 0).tap(); quote(app, 1).tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（2）")
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["人物A"].tap()
        XCTAssertTrue(quote(app, 0).label.contains("人物: 人物A")); XCTAssertTrue(quote(app, 1).label.contains("未選択"))
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled)
        openVisibleLabels(app); app.buttons["ManualDialogueReselectRecent"].tap()
        screenshot(app, "fulltext-two-reselected")
        app.buttons["ManualDialogueClearSelection"].tap()
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled)
        XCTAssertFalse(app.buttons["ManualDialogueClearSelection"].isEnabled)
        XCTAssertTrue(quote(app, 0).label.contains("人物: 人物A")); XCTAssertTrue(quote(app, 0).label.contains("未選択"))
        app.terminate(); app.launchArguments = ["-ManualDialogueUITesting"]; app.launch()
        XCTAssertTrue(quote(app, 0).waitForExistence(timeout: 20)); XCTAssertTrue(quote(app, 0).label.contains("人物: 人物A"))
        quote(app, 0).tap(); app.buttons["ManualDialogueAssign"].tap(); app.buttons["解除（未割り当てに戻す）"].tap()
        XCTAssertTrue(quote(app, 0).label.contains("未割り当て")); XCTAssertTrue(quote(app, 1).label.contains("人物: 人物A"))
        app.buttons["次ページ"].tap(); XCTAssertTrue(quote(app, 0).waitForExistence(timeout: 5))
        XCTAssertTrue(quote(app, 0).label.contains("ページを切り替えました"))
    }
    func testNarrativeIgnoredSameLineQuotesCancelAndRotation() throws {
        let app = launch()
        // The first quote follows narrative on the same line. Tap the narrative through its glyph location.
        let first = quote(app, 0)
        first.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: -30, dy: 0)).tap()
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled)
        first.tap(); quote(app, 1).tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（2）")
        app.buttons["ManualDialogueAssign"].tap()
        if app.buttons["キャンセル"].exists { app.buttons["キャンセル"].tap() }
        else { app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(quote(app, 0).label.contains("未割り当て")); XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（2）")
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["通常会話音声（明示指定）"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = NSPredicate { _, _ in app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height }
        expectation(for: landscape, evaluatedWith: nil); waitForExpectations(timeout: 5)
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（0）")
        XCTAssertTrue(quote(app, 0).label.contains("通常会話音声"))
        screenshot(app, "fulltext-landscape")
        XCUIDevice.shared.orientation = .portrait
        let portrait = NSPredicate { _, _ in app.windows.firstMatch.frame.height > app.windows.firstMatch.frame.width }
        expectation(for: portrait, evaluatedWith: nil); waitForExpectations(timeout: 5)
        app.buttons["人物・声"].tap(); back(app)
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（0）")
        screenshot(app, "fulltext-portrait")
    }
    private func revealSheetAction(_ app: XCUIApplication, _ label: String) {
        let action=app.buttons[label]
        for _ in 0..<12 {
            if action.exists && action.isHittable {break}
            app.swipeUp()
        }
        if !action.exists || !action.isHittable {screenshot(app,"manual-sheet-action-failure");print(app.debugDescription)}
        XCTAssertTrue(action.exists && action.isHittable,"The requested action must be reachable in the scrolling voice sheet")
    }
    func testCreateSpeakerReturnAndChooseIt() throws {
        let app = launch()
        addPerson(app, "新しい声の人物")
        app.tables.cells["ManualDialogueSpeakerSettings"].tap()
        let add = app.tables.staticTexts["新しく話者設定を追加する"]
        XCTAssertTrue(add.waitForExistence(timeout: 5)); add.tap()
        let input = app.textFields.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5)); input.tap()
        let name = "手動UITest-" + String(UUID().uuidString.prefix(6))
        input.typeText(name)
        app.buttons["OK"].firstMatch.tap()
        back(app)
        app.tables.staticTexts["新しい声の人物"].tap()
        revealSheetAction(app,name);app.buttons[name].tap()
        XCTAssertTrue(app.buttons[name].waitForNonExistence(timeout: 5))
        // The empty-voice picker also exposes creation; verify its sheet dismisses before navigation.
        app.tables.staticTexts["新しい声の人物"].tap()
        revealSheetAction(app,"話者設定を作成・編集")
        app.buttons["話者設定を作成・編集"].tap()
        if !add.waitForExistence(timeout: 5) {
            screenshot(app,"manual-speaker-revisit-failure");print(app.debugDescription)
            XCTFail("Speaker settings must reopen from the voice menu");return
        }
        XCTAssertTrue(app.navigationBars["発話設定"].exists)
        screenshot(app,"manual-speaker-settings-revisited");back(app);back(app)
        quote(app, 0).tap(); app.buttons["ManualDialogueAssign"].tap(); app.buttons["新しい声の人物"].tap()
        XCTAssertTrue(quote(app, 0).label.contains(name))
    }
    func testLongTextScrollAndPeopleReturn() throws {
        let app = launch(["-ManualDialogueUITestingLong", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"])
        let person = "Position Check"

        let document = app.textViews["ManualDialogueDocument"]
        let narrativeQuery = document.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualDialogueNarrative-'"))
        let initialNarrative = narrativeQuery.allElementsBoundByIndex.map(\.identifier)
        XCTAssertFalse(initialNarrative.isEmpty)
        for _ in 0..<4 { document.swipeUp() }
        let scrolledNarrative = narrativeQuery.allElementsBoundByIndex.map(\.identifier)
        XCTAssertFalse(scrolledNarrative.isEmpty)
        XCTAssertNotEqual(scrolledNarrative, initialNarrative)
        let visibleQuotes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualDialogueCandidate-'"))
        let index = try XCTUnwrap((0..<visibleQuotes.count).first { visibleQuotes.element(boundBy: $0).isHittable })
        let quote = app.buttons[visibleQuotes.element(boundBy: index).identifier]
        XCTAssertNotEqual(quote.identifier, "ManualDialogueCandidate-0")
        quote.tap()
        app.buttons["ManualDialogueAssign"].tap()
        app.buttons[person].tap()
        XCTAssertTrue(quote.label.contains(person))
        quote.tap()
        let before = quote.frame.midY

        app.buttons["人物・声"].tap()
        app.tables.staticTexts[person].tap()
        XCTAssertTrue(app.cells["SharedSpeaker-検証用システム音声"].waitForExistence(timeout: 5))
        back(app)
        back(app)
        XCTAssertTrue(quote.isHittable)
        XCTAssertTrue(quote.label.contains("選択中"))
        XCTAssertEqual(quote.frame.midY, before, accuracy: 3)
        screenshot(app, "fulltext-long-avatar-after-picker")
    }
    func testEntryFromNovelDetailAndReopenPosition() throws {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueUITestingDetail", "-ManualDialogueUITestingLong"]; app.launch()
        let entry = app.tables.cells["ManualDialogueEntry"]
        for _ in 0..<8 { if entry.exists && entry.isHittable { break }; app.tables.firstMatch.swipeUp() }
        XCTAssertTrue(entry.waitForExistence(timeout: 3)); entry.tap()
        XCTAssertTrue(quote(app, 0).waitForExistence(timeout: 20))
        app.textViews["ManualDialogueDocument"].swipeUp()
        let visibleQuotes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualDialogueCandidate-'"))
        let retainedQuote = (0..<visibleQuotes.count).map { visibleQuotes.element(boundBy: $0) }.first { $0.isHittable }!
        let retainedID = retainedQuote.identifier; retainedQuote.tap()
        back(app); entry.tap()
        XCTAssertTrue(app.buttons[retainedID].waitForExistence(timeout: 10)); XCTAssertTrue(app.buttons[retainedID].isHittable)
        XCTAssertTrue(app.buttons[retainedID].label.contains("選択中"))
        app.buttons["次ページ"].tap(); XCTAssertTrue(quote(app, 0).label.contains("ページを切り替えました"))
        quote(app, 0).tap(); back(app)
        entry.tap(); XCTAssertTrue(quote(app, 0).waitForExistence(timeout: 10))
        XCTAssertTrue(quote(app, 0).label.contains("ページを切り替えました")); XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（1）")
    }
}

extension ManualDialogueUITests {
    private func feedbackGeometry(_ app: XCUIApplication) throws -> [String: Any] {
        let string = try XCTUnwrap(app.otherElements["ManualDialogueGeometry"].value as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any])
    }
    private func feedbackCapture(_ app: XCUIApplication, _ phase: String) throws {
        let assign = app.buttons["ManualDialogueAssign"]
        let tab = app.tabBars.firstMatch
        let tabFrame = tab.exists ? tab.frame : CGRect.zero
        print("ManualDialogue.FeedbackAfter \(phase) assign=\(assign.frame) tabs=\(tabFrame) hittable=\(assign.isHittable) geometry=\(try feedbackGeometry(app))")
        XCTAssertTrue(assign.isHittable)
        XCTAssertTrue(assign.frame.intersection(tabFrame).isEmpty || assign.frame.intersection(tabFrame).isNull)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(assign.frame))
        screenshot(app, "feedback-after-" + phase)
    }
    private func cancelFeedbackSheet(_ app: XCUIApplication) {
        if app.buttons["キャンセル"].exists { app.buttons["キャンセル"].tap() }
        else { app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
    }
    func testFeedbackGeometryAndAssignmentReachable() throws {
        let app = launch(["-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs"])
        quote(app, 0).tap(); quote(app, 1).tap(); quote(app, 2).tap()
        try feedbackCapture(app, "portrait-top")
        let data = try feedbackGeometry(app)
        XCTAssertEqual(data["prepareCount"] as? Int, 1)
        XCTAssertFalse((data["outlineBounds"] as? String ?? "").contains("0.0, 0.0, 0.0, 0.0"))
        app.buttons["ManualDialogueAssign"].tap()
        XCTAssertTrue(app.buttons["通常会話音声（明示指定）"].waitForExistence(timeout: 3)); cancelFeedbackSheet(app)
        XCUIDevice.shared.orientation = .landscapeLeft
        expectation(for: NSPredicate { _, _ in app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height }, evaluatedWith: nil)
        waitForExpectations(timeout: 5); try feedbackCapture(app, "landscape-top")
        XCUIDevice.shared.orientation = .portrait
        expectation(for: NSPredicate { _, _ in app.windows.firstMatch.frame.height > app.windows.firstMatch.frame.width }, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        app.terminate(); app.launchArguments += ["-ManualDialogueUITestingBottom"]; app.launch()
        let last = app.buttons.matching(NSPredicate(format: "label CONTAINS '最後の検証セリフです'")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 20)); last.tap(); try feedbackCapture(app, "portrait-bottom")
        app.buttons["ManualDialogueAssign"].tap(); XCTAssertTrue(app.buttons["通常会話音声（明示指定）"].waitForExistence(timeout: 3)); cancelFeedbackSheet(app)
        let bottom = try feedbackGeometry(app)
        XCTAssertLessThan(abs((bottom["offsetY"] as? Double ?? 0) + (bottom["textHeight"] as? Double ?? 0) - (bottom["contentHeight"] as? Double ?? 0) - (bottom["adjustedBottom"] as? Double ?? 0)), 1, "The fixture must reach the actual scroll limit")
    }
    func testFeedbackDistinctColorsLongNamesAndReveal() throws {
        let app = launch(["-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs"])
        let before = try feedbackGeometry(app), colors = try XCTUnwrap(before["colors"] as? [[String: Any]])
        let assigned = [0,1,2,3,4,5,9,10,11]
        XCTAssertEqual(Set(assigned.compactMap { colors[$0]["slot"] as? Int }).count, 9)
        XCTAssertEqual(Set(assigned.compactMap { colors[$0]["fill"] as? String }).count, 9)
        XCTAssertEqual(colors[6]["status"] as? String, "normal"); XCTAssertEqual(colors[7]["status"] as? String, "unassigned"); XCTAssertEqual(colors[8]["status"] as? String, "invalid")
        for color in colors { XCTAssertGreaterThanOrEqual(color["contrast"] as? Double ?? 0, 4.5) }
        let raw = try XCTUnwrap(app.textViews["ManualDialogueDocument"].value as? String)
        XCTAssertTrue(raw.filter { !$0.isWhitespace }.hasPrefix("「甲」『乙』「丙」"))
        let firstName = "エリザベート・フォン・ローゼンベルク", secondName = "アレクサンドラ・フォン・ヴィンターフェルト", thirdName = "クリスティアーネ・フォン・ヴァルトシュタイン"
        for (index,name) in [firstName,secondName,thirdName].enumerated() {
            XCTAssertTrue(quote(app,index).label.contains(name))
        }
        screenshot(app, "feedback-names-full")
        quote(app, 2).tap()
        XCTAssertTrue(quote(app, 2).waitForExistence(timeout: 5)); XCTAssertTrue(quote(app, 2).label.contains("選択中"))
        XCTAssertEqual(app.textViews["ManualDialogueDocument"].value as? String, raw)
        XCTAssertEqual(try feedbackGeometry(app)["prepareCount"] as? Int, 1)
        screenshot(app, "feedback-reveal-selection")
        app.buttons["人物・声"].tap(); app.cells.containing(.staticText,identifier:firstName).buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","ManualPersonRename-")).firstMatch.tap()
        let field = app.textFields["ManualCharacterName"]; field.tap()
        field.typeKey("a",modifierFlags:.command);field.typeText("改名した人物")
        XCTAssertEqual(field.value as? String, "改名した人物")
        app.buttons["ManualCharacterSave"].tap(); back(app)
        print("ManualDialogue.RenameProbe nav=\(app.navigationBars.debugDescription) q0exists=\(quote(app, 0).exists) q0label=\(quote(app, 0).exists ? quote(app, 0).label : "missing")")
        let probe = XCTAttachment(string: app.debugDescription); probe.name = "feedback-after-rename"; probe.lifetime = .keepAlways; add(probe)
        expectation(for: NSPredicate(format: "label CONTAINS '改名した人物'"), evaluatedWith: quote(app, 0)); waitForExpectations(timeout: 5)
        let renamed = try feedbackGeometry(app)
        XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(before["slots"] as? [String: Any])), NSDictionary(dictionary: try XCTUnwrap(renamed["slots"] as? [String: Any])))
        XCTAssertEqual(renamed["prepareCount"] as? Int, 1)
        app.buttons["次ページ"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS 'ページを切り替えました'"), evaluatedWith: quote(app, 0)); waitForExpectations(timeout: 5)
        XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(before["slots"] as? [String: Any])), NSDictionary(dictionary: try XCTUnwrap(try feedbackGeometry(app)["slots"] as? [String: Any])))
        app.buttons["前ページ"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS '改名した人物'"), evaluatedWith: quote(app, 0)); waitForExpectations(timeout: 5)
        XCTAssertEqual(app.textViews["ManualDialogueDocument"].value as? String, raw)
        app.terminate(); app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-UITestingAllowRotation"]; app.launch()
        XCTAssertTrue(quote(app, 0).waitForExistence(timeout: 20))
        XCTAssertTrue(quote(app, 0).label.contains("改名した人物"))
        XCTAssertEqual(NSDictionary(dictionary: try XCTUnwrap(before["slots"] as? [String: Any])), NSDictionary(dictionary: try XCTUnwrap(try feedbackGeometry(app)["slots"] as? [String: Any])))
    }
    func testFeedbackCustomBackgroundContrast() throws {
        let app = launch(["-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingCustomBackground"])
        quote(app, 0).tap(); quote(app, 1).tap(); quote(app, 2).tap()
        let colors = try XCTUnwrap(try feedbackGeometry(app)["colors"] as? [[String: Any]])
        for color in colors { XCTAssertGreaterThanOrEqual(color["contrast"] as? Double ?? 0, 4.5) }
        screenshot(app, "feedback-custom-background")
    }
}


extension ManualDialogueUITests {
    func testReviewSemanticColorsAndTwoNames() throws {
        let app = launch(["-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingTwoLabels", "-ManualDialogueUITestingBlackReader"])
        let initial = try feedbackGeometry(app)
        XCTAssertEqual(initial["editorBackground"] as? String, initial["semanticBackground"] as? String)
        XCTAssertEqual(initial["storedReaderBackground"] as? String, "0.0000/0.0000/0.0000")
        XCTAssertEqual(initial["storedReaderForeground"] as? String, "1.0000/1.0000/1.0000")
        let cards = try XCTUnwrap(initial["gutterLines"] as? [[String]])
        XCTAssertTrue(cards.flatMap{$0}.contains{$0.contains("#1 エリザベート")}); XCTAssertTrue(cards.flatMap{$0}.contains("#2 アンリ王子"))
        let colors = try XCTUnwrap(initial["colors"] as? [[String: Any]])
        XCTAssertNotEqual(colors[7]["fill"] as? String, initial["editorBackground"] as? String)
        for c in colors { XCTAssertGreaterThanOrEqual(c["contrast"] as? Double ?? 0, 4.5) }
        let raw = try XCTUnwrap(app.textViews["ManualDialogueDocument"].value as? String)
        quote(app,0).tap(); quote(app,1).tap()
        try feedbackCapture(app,"review-two-names")
        XCTAssertTrue(quote(app,0).label.contains("エリザベート・フォン・ローゼンベルク"))
        XCTAssertTrue(quote(app,1).exists || cards.flatMap{$0}.contains("#2 アンリ王子"))
        app.buttons["ManualDialogueClearSelection"].tap(); quote(app,1).tap()
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["解除（未割り当てに戻す）"].tap()
        let mixed = try feedbackGeometry(app), mixedCards = try XCTUnwrap(mixed["gutterLines"] as? [[String]])
        XCTAssertTrue(mixedCards.flatMap{$0}.contains{$0.contains("エリザベート")}); XCTAssertTrue(mixedCards.flatMap{$0}.contains{$0.contains("#2 未割り当て")})
        XCTAssertEqual(mixed["prepareCount"] as? Int, 1)
        XCTAssertEqual(app.textViews["ManualDialogueDocument"].value as? String, raw)
        XCTAssertEqual(mixed["storedReaderBackground"] as? String, "0.0000/0.0000/0.0000")
        screenshot(app,"review-mixed-unassigned")
        app.terminate()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingBlackReader", "-UITestingAllowRotation"]
        app.launch(); XCTAssertTrue(quote(app,0).waitForExistence(timeout: 20))
        let overflow = try XCTUnwrap(try feedbackGeometry(app)["gutterLines"] as? [[String]])
        XCTAssertTrue(overflow.prefix(3).allSatisfy{$0.count==1}); XCTAssertTrue(overflow.flatMap{$0}.contains{$0.contains("#3")})
        screenshot(app,"review-overflow")
    }
}


extension ManualDialogueUITests {
    func testInteractionSuccessClearRecentReselectAndStableColors() throws {
        let app = launch(["-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingTwoLabels", "-ManualDialogueUITestingBlackReader"])
        let before = try XCTUnwrap(try feedbackGeometry(app)["slots"] as? [String: Int])
        func unchangedColors() throws {
            let after = try XCTUnwrap(try feedbackGeometry(app)["slots"] as? [String: Int])
            for (id, slot) in before { XCTAssertEqual(after[id], slot) }
        }
        func chooseNormal() {
            app.buttons["ManualDialogueAssign"].tap(); app.buttons["通常会話音声（明示指定）"].tap()
            XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（0）")
            XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled)
        }
        quote(app,0).tap(); quote(app,1).tap(); chooseNormal()
        XCTAssertTrue(quote(app,0).label.contains("通常会話音声")); XCTAssertTrue(quote(app,1).label.contains("通常会話音声"))
        try unchangedColors()
        quote(app,2).tap(); XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（1）"); chooseNormal()
        XCTAssertTrue(quote(app,0).label.contains("通常会話音声")); XCTAssertTrue(quote(app,1).label.contains("通常会話音声"))
        try unchangedColors()
        openVisibleLabels(app); XCTAssertTrue(app.buttons["ManualDialogueReselectRecent"].isEnabled)
        app.buttons["ManualDialogueReselectRecent"].tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（1）")
        XCTAssertTrue(quote(app,2).label.contains("。選択中")); XCTAssertTrue(quote(app,0).label.contains("。未選択"))
        XCTAssertTrue(quote(app,2).label.contains("通常会話音声"), "Reselect changes selection only")
        screenshot(app,"interaction-reselected-target")
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["エリザベート・フォン・ローゼンベルク"].tap()
        XCTAssertTrue(quote(app,2).label.contains("人物: エリザベート")); XCTAssertTrue(quote(app,0).label.contains("通常会話音声")); XCTAssertTrue(quote(app,1).label.contains("通常会話音声"))
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled); try unchangedColors()
        quote(app,0).tap(); quote(app,1).tap(); app.buttons["ManualDialogueAssign"].tap(); cancelFeedbackSheet(app)
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（2）")
        XCTAssertTrue(quote(app,0).label.contains("通常会話音声")); try unchangedColors()
        app.buttons["ManualDialogueClearSelection"].tap()
        app.buttons["次ページ"].tap()
        expectation(for: NSPredicate(format:"label CONTAINS 'ページを切り替えました'"), evaluatedWith: quote(app,0)); waitForExpectations(timeout:5)
        openVisibleLabels(app); XCTAssertFalse(app.buttons["ManualDialogueReselectRecent"].isEnabled)
        app.buttons["前ページ"].tap()
        expectation(for: NSPredicate(format:"label CONTAINS '通常会話音声'"), evaluatedWith: quote(app,0)); waitForExpectations(timeout:5)
        openVisibleLabels(app); app.buttons["ManualDialogueReselectRecent"].tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（1）"); XCTAssertTrue(quote(app,2).label.contains("。選択中"))
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["解除（未割り当てに戻す）"].tap()
        XCTAssertTrue(quote(app,2).label.contains("未割り当て")); XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled); try unchangedColors()
        app.terminate(); app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingTwoLabels", "-ManualDialogueUITestingBlackReader", "-UITestingAllowRotation"]; app.launch()
        XCTAssertTrue(quote(app,0).waitForExistence(timeout:20)); try unchangedColors()
        screenshot(app,"interaction-stable-after-relaunch")
    }
    func testInteractionSaveFailureRetainsSelection() throws {
        let app = launch(["-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingTwoLabels", "-ManualDialogueUITestingSaveFailure"])
        quote(app,0).tap(); quote(app,1).tap()
        let original = quote(app,0).label
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["通常会話音声（明示指定）"].tap()
        XCTAssertTrue(app.alerts["保存できませんでした"].waitForExistence(timeout:5)); app.alerts.buttons["閉じる"].tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（2）"); XCTAssertEqual(quote(app,0).label,original)
        openVisibleLabels(app); XCTAssertFalse(app.buttons["ManualDialogueReselectRecent"].isEnabled)
        screenshot(app,"interaction-save-failure-keeps-selection")
    }
}


extension ManualDialogueUITests {
    func testReaderUpperButtonsMatchAfterLandscapeRotation() {
        continueAfterFailure = false
        defer { XCUIDevice.shared.orientation = .portrait }
        var expected: [String]?
        for web in [false, true] {
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset",
                                   "-ManualDialogueUITestingReader", "-ManualDialogueUITestingReaderOverflow",
                                   "-UITestingAllowRotation", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
            if web { app.launchArguments.append("-ManualDialogueUITestingReaderWeb") }
            app.launch()
            let navigation = app.navigationBars.firstMatch
            XCTAssertTrue(navigation.waitForExistence(timeout: 10))
            XCUIDevice.shared.orientation = .landscapeLeft

            let contents = navigation.buttons["目次"]
            let layout = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let size = XCUIScreen.main.screenshot().image.size
                return size.width > size.height && contents.isHittable
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [layout], timeout: 10), .completed, app.debugDescription)

            // 旧Web版は回転直後には表示されても、再試行のたびに「…」へ移していた。
            let disappears = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !contents.isHittable }, object: nil)
            disappears.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [disappears], timeout: 2), .completed)
            let labels = navigation.buttons.allElementsBoundByIndex.filter { $0.isHittable }.map(\.label)
            if let expected { XCTAssertEqual(labels, expected) } else { expected = labels }
            app.terminate()
        }
    }

    func testReaderButtonsNormalAndWebTopBottomOverflow() throws {
        continueAfterFailure = false
        for web in [false,true] {
            for overflow in [false,true] {
                let app = XCUIApplication()
                app.launchArguments = ["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueUITestingReader","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
                if web { app.launchArguments.append("-ManualDialogueUITestingReaderWeb") }
                if overflow { app.launchArguments.append("-ManualDialogueUITestingReaderOverflow") }
                app.launch()
                let label = "セリフに話者を割り当てる"
                for bottom in [false,true] {
                    if overflow {
                        let more = app.buttons.matching(NSPredicate(format:"label == %@",NSLocalizedString("SpeechViewController_moreButton_AccessibilityLabel",comment:"")))
                        // App and runner localization can differ; production's existing More label is Japanese here.
                        let menus = app.buttons.matching(NSPredicate(format:"label CONTAINS '隠れたメニュー'"))
                        XCTAssertTrue(menus.firstMatch.waitForExistence(timeout: 5))
                        let candidates = menus.count > 0 ? menus.allElementsBoundByIndex : more.allElementsBoundByIndex
                        XCTAssertGreaterThan(candidates.count,0)
                        let ordered = candidates.sorted { $0.frame.minY < $1.frame.minY }
                        (bottom ? ordered.last! : ordered.first!).tap()
                        XCTAssertTrue(app.buttons[label].waitForExistence(timeout:5)); app.buttons[label].tap()
                    } else {
                        let entries = app.buttons.matching(identifier:"ManualDialogueReaderEntry")
                        XCTAssertTrue(entries.firstMatch.waitForExistence(timeout:5)); XCTAssertEqual(entries.count,2)
                        let ordered = entries.allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }
                        (bottom ? ordered.last! : ordered.first!).tap()
                    }
                    XCTAssertTrue(quote(app,0).waitForExistence(timeout:20))
                    XCTAssertTrue(quote(app,0).label.contains("ページを切り替えました"))
                    // Change the editor's page, then ensure reopening still follows the reader's current page 2.
                    if !bottom { app.buttons["前ページ"].tap(); expectation(for:NSPredicate(format:"NOT (label CONTAINS 'ページを切り替えました')"),evaluatedWith:quote(app,0)); waitForExpectations(timeout:5) }
                    screenshot(app,"reader-entry-"+(web ? "web" : "normal")+(overflow ? "-overflow" : "-direct")+(bottom ? "-bottom" : "-top"))
                    back(app)
                    XCTAssertTrue(app.staticTexts["現在ページ2の本文・ボタン経路の検証"].waitForExistence(timeout:5))
                }
                app.terminate()
            }
        }
    }
}

final class IrodoriVoiceRegistrationUITests: XCTestCase {
    private func launch(slow: Bool = false, media: Bool = false, external: Bool = false, modelManagement: Bool = false, modelFlow: Bool = false, english: Bool = false, largeText: Bool = false, missingModel: Bool = false, legacyHidden: Bool = false, exportVoice: Bool = false, fixtureSecondVoiceName: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AppleLanguages", english ? "(en)" : "(ja)", "-AppleLocale", english ? "en_US" : "ja_JP"]
        if exportVoice { app.launchArguments.append("-IrodoriVoiceExportTesting") }
        if let fixtureSecondVoiceName { app.launchArguments += ["-IrodoriFixtureSecondVoiceName", fixtureSecondVoiceName] }
        if legacyHidden { app.launchArguments.append("-IrodoriLegacyHiddenVoiceTesting") }
        if missingModel { app.launchArguments.append("-IrodoriMissingModelTesting") }
        app.launchArguments.append("-UITestingAllowRotation")
        if modelManagement { app.launchArguments.append("-IrodoriModelManagementTesting") }
        if modelFlow { app.launchArguments.append("-IrodoriPolicyModelFlowTesting") }
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        if slow { app.launchArguments.append("-IrodoriVoiceRegistrationSlow") }
        if media { app.launchArguments.append("-IrodoriVoiceRegistrationMediaTesting") }
        if external { app.launchArguments.append("-IrodoriExternalSettingsTesting") }
        app.launch()
        return app
    }
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upward: Bool = true) {
        if !element.exists, (app.navigationBars["発話設定"].exists && app.navigationBars["発話設定"].isHittable) || (app.navigationBars["Speaker settings"].exists && app.navigationBars["Speaker settings"].isHittable) {
            let summary=app.cells["SpeakerSummary-UI検証話者"]
            if summary.exists, let value = summary.value as? String,
               value.contains("詳細を開く") || value.contains("Show details") {
                if !summary.isHittable {app.swipeUp()};summary.tap()
            }
        }
        for _ in 0..<60 {
            if element.exists && element.isHittable { return }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: upward ? 0.48 : 0.25))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: upward ? 0.25 : 0.48))
            start.press(forDuration: 0.02, thenDragTo: end)
        }
        if !element.exists || !element.isHittable {
            screenshot("irodori-reveal-failure")
            print(app.debugDescription)
        }
        XCTAssertTrue(element.exists && element.isHittable)
    }
    private func open(_ app: XCUIApplication) {
        let entry = app.cells["IrodoriVoiceEntry"]
        reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.navigationBars["登録済みの声"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["IrodoriSharedVoiceImport"].exists)
        let isFile = app.launchArguments.contains("-IrodoriVoiceRegistrationMediaTesting")
        let method = app.buttons[isFile ? "IrodoriStartFileImport" : "IrodoriStartGeneration"]
        XCTAssertTrue(method.waitForExistence(timeout: 5)); method.tap()
        let english = app.launchArguments.contains("(en)")
        XCTAssertTrue(app.navigationBars[isFile ? (english ? "Import from File" : "ファイルから声を取り込む") : (english ? "Create from Description" : "説明から声を作る")].waitForExistence(timeout: 5))
    }
    private func tapOverflowAware(_ id: String, in app: XCUIApplication) {
        if !app.buttons[id].waitForExistence(timeout: 1) {
            let more = app.buttons["OverflowBarButtonItem"]
            XCTAssertTrue(more.waitForExistence(timeout: 5)); more.tap()
        }
        app.buttons[id].tap()
    }
    private func registeredVoiceRow(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.cells.containing(NSPredicate(format: "identifier BEGINSWITH %@ OR identifier BEGINSWITH %@", "IrodoriSelect-", "IrodoriManage-")).containing(NSPredicate(format: "label == %@", name)).firstMatch
    }
    private func creatorBack(_ app: XCUIApplication, title: String) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        let button = bar.buttons.element(boundBy: 0)
        let surfaceBack = app.buttons["BackButton"].firstMatch
        if surfaceBack.exists { surfaceBack.tap() } // Duo exposes its system Back outside the navigation bar.
        else { XCTAssertTrue(button.exists); button.tap() }
    }
    private func closeCreator(_ app: XCUIApplication) {
        for title in ["説明から声を作る", "ファイルから声を取り込む", "Create from Description", "Import from File"] {
            if app.navigationBars[title].exists { creatorBack(app, title: title);break }
        }
        if app.navigationBars["声の作成・取り込み"].exists { creatorBack(app, title: "声の作成・取り込み") }
    }
    private func closeLibrary(_ app: XCUIApplication) {
        let buttons = app.buttons.matching(NSPredicate(format: "label == %@", "閉じる"))
        if buttons.count > 0 { buttons.element(boundBy: buttons.count - 1).tap() }
        else {
            let bar = app.navigationBars["登録済みの声"]
            let back = bar.buttons.matching(NSPredicate(format: "identifier == %@ OR label IN %@", "BackButton", ["発話設定", "Speaker settings"])).firstMatch
            if !back.exists || !back.isHittable {
                let cancel = bar.buttons.matching(NSPredicate(format: "label IN %@", ["キャンセル", "Cancel"])).firstMatch
                if cancel.exists { cancel.tap() }
            }
            XCTAssertTrue(back.waitForExistence(timeout: 5)); back.tap()
        }
    }
    private func replace(_ field: XCUIElement, text: String) {
        let app = XCUIApplication()
        if field.identifier == "IrodoriDetailName" || field.identifier == "IrodoriSpeakerName" {
            field.tap(); field.typeKey("a", modifierFlags: .command); field.typeText(text.isEmpty ? XCUIKeyboardKey.delete.rawValue : text)
            if !text.isEmpty { XCTAssertEqual(field.value as? String, text) }
            return
        }
        if app.alerts.firstMatch.exists {
            let previous = field.value as? String ?? ""
            field.tap()
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.utf16.count) + text)
            return
        }
        field.tap(); field.press(forDuration: 1)
        let selectAll = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["すべてを選択", "Select All"])).firstMatch
        if selectAll.waitForExistence(timeout: 2) { selectAll.tap() }
        let end = field.identifier == "IrodoriVoiceName" ? "\n" : ""
        field.typeText(text + end)
    }

    private func screenshot(_ name: String) {
        Thread.sleep(forTimeInterval: 0.5)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testExistingEntryGenerateAuditionAdoptAndRename() {
        let app = launch(); open(app)
        XCTAssertTrue(app.staticTexts["IrodoriSelectedVoice"].label.contains("登録済みの声A"))
        app.buttons["IrodoriAuditionCurrent"].tap()
        expectation(for:NSPredicate(format:"label CONTAINS %@","試聴"),evaluatedWith:app.staticTexts["IrodoriVoiceStatus"])
        waitForExpectations(timeout:5)
        screenshot("irodori-registration-available-and-current")
        app.buttons["IrodoriBrowseVoices"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("登録済みの声B")
        screenshot("irodori-voice-search")
        let existingB = app.collectionViews.element(boundBy: app.collectionViews.count - 1).cells.containing(.staticText, identifier: "登録済みの声B").firstMatch
        let selectB = existingB.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriSelect-")).firstMatch
        reveal(selectB, in: app); selectB.tap()
        XCTAssertTrue(app.staticTexts["IrodoriSelectedVoice"].label.contains("登録済みの声B"))
        app.buttons["IrodoriBrowseVoices"].tap()
        let existingA = app.collectionViews.element(boundBy: app.collectionViews.count - 1).cells.containing(.staticText, identifier: "登録済みの声A").firstMatch
        let selectA = registeredVoiceRow("登録済みの声A", in: app).buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriSelect-")).firstMatch
        reveal(selectA, in: app, upward: false); selectA.tap()
        let plus = app.steppers["IrodoriSeedStepper"].buttons.element(boundBy: 1)
        reveal(plus,in:app); plus.tap()
        XCTAssertEqual(app.textFields["IrodoriGenerationSeed"].value as? String,"2")
        app.steppers["IrodoriSeedStepper"].buttons.element(boundBy: 0).tap()
        let generate = app.buttons["IrodoriGenerateVoice"]
        reveal(generate, in: app); XCTAssertTrue(generate.isEnabled); generate.tap()
        let audition = app.buttons["IrodoriAuditionCandidate"]
        reveal(audition, in: app); XCTAssertTrue(audition.waitForExistence(timeout: 10))
        XCTAssertTrue(audition.isHittable, "Candidate must be reachable below the generation controls")
        let name = app.textFields["IrodoriVoiceName"]
        reveal(name, in: app); replace(name, text: "Generated Voice")
        screenshot("irodori-registration-candidate")
        XCTAssertTrue(app.buttons["IrodoriAuditionSource"].exists)
        app.buttons["IrodoriAuditionSource"].tap()
        audition.tap()
        let adopt = app.buttons["IrodoriAdoptVoice"]
        let enabled = NSPredicate(format: "enabled == true")
        expectation(for: enabled, evaluatedWith: adopt); waitForExpectations(timeout: 10)
        adopt.tap()
        let status = app.staticTexts["IrodoriVoiceStatus"]
        expectation(for: NSPredicate(format: "label CONTAINS %@", "登録して採用しました"), evaluatedWith: status)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.buttons["IrodoriAdoptVoice"].exists)
        let current = app.staticTexts["IrodoriSelectedVoice"]
        reveal(current, in: app, upward: false)
        XCTAssertTrue(current.label.contains("Generated Voice"))
        app.buttons["IrodoriBrowseVoices"].tap()
        let cell = registeredVoiceRow("Generated Voice", in: app)
        let details = cell.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriDetails-")).firstMatch
        reveal(details, in: app); details.tap()
        XCTAssertTrue(app.textFields["IrodoriDetailName"].waitForExistence(timeout: 5))
        replace(app.textFields["IrodoriDetailName"], text: "Renamed Voice")
        app.buttons["IrodoriDetailSave"].tap()
        closeLibrary(app)
        expectation(for: NSPredicate(format: "label CONTAINS %@", "Renamed Voice"), evaluatedWith: current)
        waitForExpectations(timeout: 5)
        screenshot("irodori-registration-adopted-and-renamed")
        closeCreator(app)
        closeLibrary(app)
        XCTAssertTrue(app.cells["IrodoriVoiceEntry"].staticTexts["Renamed Voice"].exists)
        app.buttons["台詞割当（検証）"].tap()
        app.buttons["人物・声"].tap()
        let person = app.tables.staticTexts["声登録の検証人物"]
        XCTAssertTrue(person.waitForExistence(timeout: 5)); person.tap()
        let assignedSpeaker = app.buttons.matching(NSPredicate(format: "label IN %@", ["UI検証話者", "標準：UI検証話者"])).firstMatch
        XCTAssertTrue(assignedSpeaker.waitForExistence(timeout: 5), app.debugDescription)
        assignedSpeaker.tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let quote = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(quote.waitForExistence(timeout: 5)); quote.tap()
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["声登録の検証人物"].tap()
        XCTAssertTrue(quote.label.contains("声登録の検証人物"))
        screenshot("irodori-registration-manual-person-assigned")
    }
    func testBackAndCancelDuringGenerationPreservePreviousVoice() {
        let app = launch(slow: true); open(app)
        let generate = app.buttons["IrodoriGenerateVoice"]
        reveal(generate, in: app); generate.tap()
        let cancel = app.buttons["IrodoriCancelWork"]
        reveal(cancel, in: app); XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        screenshot("irodori-registration-generating-cancel")
        cancel.tap()
        closeCreator(app)
        closeLibrary(app)
        open(app)
        XCTAssertTrue(app.staticTexts["IrodoriSelectedVoice"].label.contains("登録済みの声A"))
        XCTAssertFalse(app.buttons["IrodoriAdoptVoice"].exists)
        screenshot("irodori-registration-cancel-return")
    }
    func testLanguagePrecedesEngineAndFiltersJapaneseOnlyEngines() {
        let app=launch()
        let language=app.cells["SpeechLanguage-UI検証話者"]
        let engine=app.cells["SpeechEngine-UI検証話者"]
        reveal(language,in:app); XCTAssertTrue(engine.exists)
        XCTAssertLessThan(language.frame.minY,engine.frame.minY)
        func choose(_ code: String) {
            reveal(language,in:app,upward:false); language.tap()
            let option=app.alerts.buttons.matching(NSPredicate(format:"label CONTAINS %@",code)).firstMatch
            let options=app.alerts.scrollViews.element(boundBy:1)
            for _ in 0..<5 { options.swipeDown() }
            for _ in 0..<20 {
                if option.exists && option.isHittable { break }
                let scroll=app.alerts.scrollViews.element(boundBy:1)
                scroll.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.7)).press(forDuration:0.02,thenDragTo:scroll.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)))
            }
            if !option.exists || !option.isHittable { screenshot("irodori-language-diagnostic"); print(app.debugDescription) }
            XCTAssertTrue(option.exists && option.isHittable); option.tap()
        }
        choose("en-")
        engine.tap()
        XCTAssertFalse(app.alerts.buttons["Irodori-TTS"].exists)
        XCTAssertFalse(app.alerts.buttons["VOICEVOX"].exists)
        app.alerts.buttons["キャンセル"].tap()
        choose("ja-JP")
        engine.tap()
        XCTAssertTrue(app.alerts.buttons["Irodori-TTS"].waitForExistence(timeout:5))
        app.alerts.buttons["Irodori-TTS"].tap()
        screenshot("irodori-language-before-engine")
        open(app)
    }

    func testAudioRangePreviewAndCandidateDoNotChangeCurrentVoiceBeforeAdoption() {
        let app=launch(media:true); open(app)
        let start=app.textFields["IrodoriClipStart"], end=app.textFields["IrodoriClipEnd"]
        reveal(start,in:app); XCTAssertTrue(start.waitForExistence(timeout:10))
        replace(start,text:"0.25"); replace(end,text:"8.25")
        XCTAssertEqual(Double(start.value as? String ?? ""),0.25)
        XCTAssertEqual(Double(end.value as? String ?? ""),8.25)
        let all = app.buttons["IrodoriRangeAll"]; reveal(all, in: app); all.tap()
        let undo = app.buttons["IrodoriRangeUndo"]; XCTAssertTrue(undo.isEnabled); undo.tap()
        XCTAssertEqual(Double(start.value as? String ?? ""),0.25); XCTAssertEqual(Double(end.value as? String ?? ""),8.25)
        XCTAssertFalse(app.buttons["IrodoriImportLocalCatalog"].exists)
        XCTAssertFalse(app.buttons["制作者向け：ローカルカタログを登録"].exists)
        let preview=app.buttons["IrodoriAuditionRange"]
        reveal(preview,in:app); screenshot("irodori-audio-range")
        preview.tap()
        let pause = app.buttons["IrodoriPauseRange"]
        reveal(pause,in:app)
        if !pause.exists { screenshot("irodori-range-playback-failure"); print(app.debugDescription) }
        XCTAssertTrue(pause.exists); pause.tap()
        XCTAssertEqual(pause.label,"範囲試聴を再開")
        XCTAssertTrue(app.staticTexts["IrodoriMediaPosition"].label.contains("原音声の先頭から"))
        screenshot("irodori-paused-range-position")
        app.buttons["IrodoriMarkEnd"].tap()
        XCTAssertFalse(app.buttons["IrodoriPauseRange"].exists)
        let prepare=app.buttons["IrodoriPrepareRange"]
        reveal(prepare,in:app)
        expectation(for:NSPredicate(format:"enabled == true"),evaluatedWith:prepare); waitForExpectations(timeout:10)
        prepare.tap()
        let candidate=app.buttons["IrodoriAuditionCandidate"]
        reveal(candidate,in:app);XCTAssertTrue(candidate.waitForExistence(timeout:10)); XCTAssertTrue(candidate.isHittable)
        XCTAssertEqual(app.textFields["IrodoriVoiceName"].value as? String,"UI範囲音声")
        screenshot("irodori-imported-candidate")
        app.buttons["候補を破棄"].tap()
        let current=app.staticTexts["IrodoriSelectedVoice"]; reveal(current,in:app,upward:false)
        XCTAssertTrue(current.label.contains("登録済みの声A"))
    }

    func testRegisteredCurrentVoicePreviewButtonJapanese() { checkRegisteredCurrentVoicePreviewButton(english: false) }
    func testRegisteredCurrentVoicePreviewButtonEnglish() { checkRegisteredCurrentVoicePreviewButton(english: true) }

    private func checkRegisteredCurrentVoicePreviewButton(english: Bool) {
        let app = launch(slow: true, english: english)
        let entry = app.cells["IrodoriVoiceEntry"]
        reveal(entry, in: app)
        entry.tap()

        let preview = app.buttons["IrodoriLibraryAuditionCurrent"]
        reveal(preview, in: app)
        let startLabel = english ? "Preview current voice" : "現在の声を試聴"
        let stopLabel = english ? "Stop Preview" : "試聴を停止"
        XCTAssertEqual(preview.label, startLabel)
        preview.tap()
        let stopping = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", stopLabel), object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [stopping], timeout: 5), .completed, "Actual label: \(preview.label)")
        preview.tap()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", startLabel), object: preview)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
    }

    func testDirectLibrarySearchSelectionAndReturnLabel() {
        let app = launch()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in:app)
        let originalY = entry.frame.minY
        entry.tap()
        XCTAssertTrue(app.buttons["IrodoriStartGeneration"].waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["IrodoriGenerateVoice"].exists)
        let search = app.searchFields.firstMatch; search.tap(); search.typeText("登録済みの声B")
        let row = app.cells.containing(.staticText, identifier:"登録済みの声B").firstMatch
        let select = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriSelect-")).firstMatch
        let selectID = select.identifier; select.tap()
        XCTAssertTrue(entry.waitForExistence(timeout:5))
        XCTAssertTrue(entry.staticTexts["登録済みの声B"].exists)
        XCTAssertEqual(entry.frame.minY,originalY,accuracy:2,"Voice selection must preserve the existing settings rows and scroll position")
        entry.tap(); XCTAssertTrue(app.staticTexts["IrodoriLibraryCurrentVoice"].waitForExistence(timeout:5))
        let same = app.buttons[selectID]; reveal(same, in: app); XCTAssertEqual(same.value as? String, "選択中"); same.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5)); XCTAssertTrue(entry.staticTexts["登録済みの声B"].exists)
        entry.tap(); XCTAssertTrue(app.staticTexts["IrodoriLibraryCurrentVoice"].waitForExistence(timeout:5))
        screenshot("irodori-direct-library")
        app.buttons["IrodoriStartGeneration"].tap()
        XCTAssertTrue(app.navigationBars["説明から声を作る"].waitForExistence(timeout:5)); closeCreator(app)
        XCTAssertTrue(app.buttons["IrodoriStartGeneration"].waitForExistence(timeout:5))
        closeLibrary(app)
        XCTAssertTrue(entry.waitForExistence(timeout:5)); XCTAssertTrue(entry.staticTexts["登録済みの声B"].exists)
    }

    func testFullPageCreateSearchSectionsAndConfirmedPermanentLibraryDeletion() {
        let app=launch()
        let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        XCTAssertTrue(app.staticTexts["検索"].waitForExistence(timeout:5))
        XCTAssertTrue(app.staticTexts["声を追加"].exists)
        app.buttons["IrodoriEditVoices"].tap()
        let a = registeredVoiceRow("登録済みの声A", in: app)
        XCTAssertFalse(a.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriTrash-")).firstMatch.isEnabled)
        let b = registeredVoiceRow("登録済みの声B", in: app)
        let remove = b.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriTrash-")).firstMatch
        reveal(remove,in:app); remove.tap()
        XCTAssertTrue(app.alerts["声を完全に削除しますか？"].waitForExistence(timeout:5))
        app.alerts.buttons["キャンセル"].tap();XCTAssertTrue(b.exists)
        remove.tap();app.alerts.buttons["完全に削除"].tap()
        XCTAssertTrue(app.staticTexts["声ファイルと元音声を削除しました。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.cells.containing(.staticText,identifier:"登録済みの声B").firstMatch.exists)
        XCTAssertFalse(app.staticTexts["以前に一覧から外した声"].exists)
        screenshot("irodori-permanent-deleted")
        let add=app.buttons["IrodoriStartGeneration"];reveal(add,in:app,upward:false);add.tap()
        XCTAssertTrue(app.navigationBars["説明から声を作る"].waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["一覧へ戻る"].exists)
        let creatorBar = app.navigationBars["説明から声を作る"]
        let creatorBack = creatorBar.buttons.element(boundBy:0)
        print("IRODORI_CREATOR_NAV_GEOMETRY bar=\(creatorBar.frame) back=\(creatorBack.frame) screen=\(app.frame)")
        XCTAssertGreaterThanOrEqual(creatorBar.frame.minY,0)
        XCTAssertTrue(creatorBack.isHittable)
        screenshot("irodori-full-page-creator")
        closeCreator(app)
        XCTAssertTrue(app.buttons["IrodoriStartGeneration"].waitForExistence(timeout:5))
        closeLibrary(app);XCTAssertTrue(entry.waitForExistence(timeout:5))
        XCTAssertTrue(entry.staticTexts["登録済みの声A"].exists)
    }

    func testExternalVoiceRenameSelectionDeletionAndEngineUpdatesKeepSettingsCurrent() {
        let app=launch(external:true)
        let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app)
        let y=entry.frame.minY
        let update=app.buttons["外部変更（検証）"]
        update.tap()
        XCTAssertTrue(entry.staticTexts["外部で改名した声"].waitForExistence(timeout:5))
        XCTAssertEqual(entry.frame.minY,y,accuracy:2)
        update.tap()
        XCTAssertTrue(entry.staticTexts["登録済みの声B"].waitForExistence(timeout:5))
        XCTAssertEqual(entry.frame.minY,y,accuracy:2)
        screenshot("irodori-settings-stable-position")
        update.tap()
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:entry);waitForExpectations(timeout:5)
        update.tap();XCTAssertTrue(entry.waitForExistence(timeout:5))
        update.tap()
        XCTAssertTrue(entry.staticTexts["登録済みの声B（削除済み）"].waitForExistence(timeout:5))
        update.tap();XCTAssertTrue(entry.staticTexts["登録済みの声B"].waitForExistence(timeout:5))
    }

    func testExternalVoiceChangeKeepsTextEditingFocus() {
        let app=launch(external:true)
        let text=app.textViews.firstMatch
        XCTAssertTrue(text.waitForExistence(timeout:5));text.tap();text.typeText(" FocusOne")
        let before=text.value as? String, originalY=text.frame.minY
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let update=app.buttons["外部変更（検証）"]
        update.tap();update.tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertEqual(text.value as? String,before)
        XCTAssertEqual(text.frame.minY,originalY,accuracy:2)
        text.typeText(" FocusTwo")
        XCTAssertTrue((text.value as? String ?? "").contains("FocusTwo"))
        screenshot("irodori-settings-editing-focus")
    }

    func testSpeakerSettingsBaselineProfile10_100_300() {
        continueAfterFailure=false
        for count in [10,100,300] {
            let app=XCUIApplication()
            app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsPerformanceTesting","-SpeakerSettingsFixtureCount",String(count),"-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
            let start=Date();app.launch()
            let profile=app.staticTexts["SpeakerSettingsProfile"]
            XCTAssertTrue(profile.waitForExistence(timeout:120))
            expectation(for:NSPredicate(format:"value CONTAINS %@","\"searchReady\":true"),evaluatedWith:profile);waitForExpectations(timeout:20)
            let value=profile.value as? String ?? ""
            print("SPEAKER_SETTINGS_PROFILE requested=\(count) launchToReady=\(Date().timeIntervalSince(start)) \(value)")
            let attachment=XCTAttachment(data:Data(value.utf8),uniformTypeIdentifier:"public.json");attachment.name="Speaker settings profile \(count)";attachment.lifetime = .keepAlways;add(attachment)
            app.terminate()
        }
    }

    func testUnnamedUUIDStandardIsLabeledInSpeakerSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-SpeakerUnnamedStandardTesting", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let standard = app.cells["SpeakerSummary-4E869F64-E381-4938-B305-61C5BF701E30"]
        XCTAssertTrue(standard.waitForExistence(timeout: 5))
        XCTAssertEqual(standard.label, "標準")
        XCTAssertTrue(standard.staticTexts["標準"].exists)
        standard.tap()
        XCTAssertEqual(standard.label, "標準")
    }
    func testSpeakerSummaryLazyExpandSearchPinAndAddReveal() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsSummaryTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        XCTAssertFalse(app.cells["IrodoriVoiceEntry"].exists)
        let search=app.searchFields["SpeakerSettingsSearch"]
        XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("ひかり")
        let target=app.cells["SpeakerSummary-話者10"]
        XCTAssertTrue(target.waitForExistence(timeout:5));reveal(target,in:app);target.tap()
        let engine=app.cells["SpeechEngine-話者10"];XCTAssertTrue(engine.waitForExistence(timeout:10))
        search.tap();search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:3)+"一致しない")
        XCTAssertTrue(target.exists,"An edited setting must remain visible even outside the filter")
        reveal(target,in:app,upward:false);target.tap()
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:target);waitForExpectations(timeout:5)
        search.tap();search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:5)+"こはる")
        XCTAssertTrue(app.cells["SpeakerSummary-あおい"].waitForExistence(timeout:5))
        XCTAssertFalse(app.cells["SpeakerSummary-話者2"].exists)
        screenshot("speaker-summary-search")
        let add=app.cells.containing(.staticText,identifier:"新しく話者設定を追加する").firstMatch
        reveal(add,in:app,upward:false);add.tap()
        let input=app.textFields.firstMatch;XCTAssertTrue(input.waitForExistence(timeout:5));input.tap();input.typeText("新規設定3")
        app.buttons["OK"].firstMatch.tap()
        let added=app.cells.matching(NSPredicate(format:"label == %@","新規設定3")).firstMatch;XCTAssertTrue(added.waitForExistence(timeout:10))
        let addedID=String(added.identifier.dropFirst("SpeakerSummary-".count));XCTAssertNotNil(UUID(uuidString:addedID))
        XCTAssertTrue(added.isHittable);XCTAssertTrue((added.value as? String ?? "").contains("詳細を閉じる"))
        screenshot("speaker-summary-added-and-opened")
        added.tap();XCTAssertFalse(app.cells["SpeechEngine-"+addedID].exists)
    }

    func testSpeakerSettingsEditCanDeleteMultipleAndKeepsDefault() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-SpeakerSettingsBulkEditTesting", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let edit = app.buttons["SpeakerSettingsEdit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10)); edit.tap()
        let all = app.buttons["SpeakerSettingsSelectVisible"]
        let remove = app.buttons["SpeakerSettingsDeleteSelected"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        XCTAssertFalse(remove.isEnabled)
        let one = app.cells["SpeakerSummary-話者2"]
        reveal(one, in: app); one.tap()
        XCTAssertTrue(remove.isEnabled)
        XCTAssertEqual(remove.value as? String, "1")
        one.tap(); XCTAssertFalse(remove.isEnabled)
        all.tap(); XCTAssertTrue(remove.isEnabled); remove.tap()
        let confirm = app.alerts.firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.buttons["キャンセル"].tap()
        XCTAssertTrue(remove.isEnabled); remove.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.buttons["選択した発話設定を削除"].tap()
        XCTAssertTrue(app.cells["SpeakerSummary-話者2"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.cells["SpeakerSummary-話者10"].waitForNonExistence(timeout: 5))
        let standard = app.cells["SpeakerSummary-UI検証話者"]
        XCTAssertTrue(standard.waitForExistence(timeout: 5))
        XCTAssertFalse(remove.isEnabled)
        app.buttons["SpeakerSettingsDone"].tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        XCTAssertTrue(edit.exists)
    }

    func testSpeakerSummaryExternalRenameVoiceChangeAndStandardProtection() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsSummaryTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let search=app.searchFields["SpeakerSettingsSearch"];XCTAssertTrue(search.waitForExistence(timeout:5))
        search.tap();search.typeText("登録済みの声A")
        let target=app.cells["SpeakerSummary-話者2"];XCTAssertTrue(target.waitForExistence(timeout:5));reveal(target,in:app);target.tap()
        XCTAssertTrue(app.cells["SpeechEngine-話者2"].waitForExistence(timeout:10))
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:app.keyboards.firstMatch);waitForExpectations(timeout:5)
        let y=target.frame.minY, update=app.buttons["一覧更新（検証）"]
        update.tap()
        expectation(for:NSPredicate(format:"value CONTAINS %@","改名した登録声"),evaluatedWith:target);waitForExpectations(timeout:5)
        XCTAssertEqual(target.frame.minY,y,accuracy:2)
        target.tap();expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:target);waitForExpectations(timeout:5)
        search.tap();search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:7)+"改名した登録声")
        XCTAssertTrue(target.waitForExistence(timeout:5));reveal(target,in:app);target.tap()
        XCTAssertTrue(app.cells["SpeechEngine-話者2"].waitForExistence(timeout:5))
        update.tap();expectation(for:NSPredicate(format:"value CONTAINS %@","登録済みの声B"),evaluatedWith:target);waitForExpectations(timeout:5)
        reveal(target,in:app,upward:false);target.tap()
        search.tap();search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:7))
        let cancelSearch = app.buttons.matching(NSPredicate(format: "label IN %@", ["キャンセル", "閉じる"])).firstMatch
        XCTAssertTrue(cancelSearch.waitForExistence(timeout: 5)); cancelSearch.tap()
        update.tap()
        let standard=app.cells["SpeakerSummary-話者10"]
        XCTAssertTrue(standard.waitForExistence(timeout:5));reveal(standard,in:app,upward:false)
        XCTAssertTrue(standard.label.contains("標準"));standard.tap()
        XCTAssertTrue(app.cells["SpeechEngine-話者10"].waitForExistence(timeout:5))
        XCTAssertFalse(app.cells["SpeakerRemove-話者10"].exists)
        reveal(standard,in:app,upward:false);standard.tap()
        update.tap();search.tap();search.typeText("削除済み")
        XCTAssertTrue(app.cells["SpeakerSummary-UI検証話者"].waitForExistence(timeout:5))
        update.tap();expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:app.cells["SpeakerSummary-UI検証話者"]);waitForExpectations(timeout:5)
        screenshot("speaker-summary-external-updates")
    }

    func testStandardSpeakerCannotRenameAndNewStandardLosesRenameAction() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerStandardRenameTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let standard=app.cells["SpeakerSummary-UI検証話者"];XCTAssertTrue(standard.waitForExistence(timeout:5))
        XCTAssertTrue(standard.label.contains("標準"));XCTAssertTrue(standard.label.contains("過去の標準名"));reveal(standard,in:app);standard.tap()
        XCTAssertTrue(app.cells["SpeechEngine-UI検証話者"].waitForExistence(timeout:5));XCTAssertFalse(app.cells["RenameSpeaker-UI検証話者"].exists)
        standard.tap()
        let ordinary=app.cells.matching(NSPredicate(format:"label == %@","標準")).firstMatch;reveal(ordinary,in:app);ordinary.tap()
        let id=String(ordinary.identifier.dropFirst("SpeakerSummary-".count)),rename=app.cells["RenameSpeaker-"+String(ordinary.identifier.dropFirst("SpeakerSummary-".count))]
        reveal(rename,in:app);rename.tap()
        let input=app.textFields.firstMatch;XCTAssertTrue(input.waitForExistence(timeout:5));replace(input,text:"改名可能な一般設定");app.buttons["保存"].firstMatch.tap()
        let row=app.cells["SpeakerSummary-"+id];XCTAssertTrue(row.label.contains("改名可能な一般設定"))
        app.buttons["標準を変更（検証）"].tap()
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:rename);waitForExpectations(timeout:5)
        XCTAssertTrue(row.label.contains("標準"));XCTAssertTrue(row.label.contains("改名可能な一般設定"))
        screenshot("standard-speaker-rename-protection")
    }

    func testSpeakerDisplayNameUUIDSelectionInNovelAndSection() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerDisplayNameSelectionTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let two=app.cells.matching(NSPredicate(format:"label == %@","選択用話者2")).firstMatch
        let ten=app.cells.matching(NSPredicate(format:"label == %@","選択用話者10")).firstMatch
        let search=app.searchFields["SpeakerSettingsSearch"];XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("選択用話者")
        XCTAssertTrue(two.waitForExistence(timeout:5));XCTAssertTrue(ten.exists);XCTAssertLessThan(two.frame.minY,ten.frame.minY)
        app.buttons["キャンセル"].tap();app.buttons["作品設定（検証）"].tap()
        let novel=app.cells["NovelDefaultSpeaker"];reveal(novel,in:app)
        XCTAssertTrue(novel.staticTexts["選択用話者2"].exists);novel.tap()
        XCTAssertTrue(app.buttons["選択用話者10"].waitForExistence(timeout:5));app.buttons["選択用話者10"].tap()
        XCTAssertTrue(novel.staticTexts["選択用話者10"].waitForExistence(timeout:5))
        screenshot("speaker-display-name-novel-selection")
        app.navigationBars.buttons.element(boundBy:0).tap();app.buttons["話者変更（検証）"].tap()
        let sectionTitle=app.cells.containing(.staticText,identifier:"表示名の会話設定: 「 …… 」").firstMatch
        if sectionTitle.exists {reveal(sectionTitle,in:app);sectionTitle.tap()}
        else {let title=app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH %@","表示名の会話設定:")).firstMatch;reveal(title,in:app);title.tap()}
        let section=app.cells["SectionSpeaker-表示名の会話設定"];reveal(section,in:app)
        XCTAssertTrue(section.staticTexts["選択用話者2"].exists);section.tap()
        XCTAssertTrue(app.buttons["選択用話者10"].waitForExistence(timeout:5));app.buttons["選択用話者10"].tap()
        XCTAssertTrue(section.staticTexts["選択用話者10"].waitForExistence(timeout:5));screenshot("speaker-display-name-section-selection")
    }
    func testSpeakerDisplayNamePersistenceAfterAppRestartAndAssignments() {
        continueAfterFailure=false
        let token=UUID().uuidString,app=XCUIApplication()
        app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerDisplayNamePersistence",token,"-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let add=app.cells.containing(.staticText,identifier:"新しく話者設定を追加する").firstMatch;reveal(add,in:app);add.tap()
        let input=app.textFields.firstMatch;XCTAssertTrue(input.waitForExistence(timeout:5));input.tap();input.typeText("保存する声2");app.buttons["OK"].firstMatch.tap()
        let created=app.cells.matching(NSPredicate(format:"label == %@","保存する声2")).firstMatch;XCTAssertTrue(created.waitForExistence(timeout:5))
        let id=String(created.identifier.dropFirst("SpeakerSummary-".count));XCTAssertNotNil(UUID(uuidString:id))
        let rename=app.cells["RenameSpeaker-"+id];reveal(rename,in:app);rename.tap()
        let name=app.textFields.firstMatch;XCTAssertTrue(name.waitForExistence(timeout:5));replace(name,text:"再起動後の声");app.buttons["保存"].firstMatch.tap()
        app.buttons["台詞割当（検証）"].tap();app.buttons["人物・声"].tap();app.staticTexts["声登録の検証人物"].tap()
        XCTAssertTrue(app.buttons["再起動後の声"].waitForExistence(timeout:5));app.buttons["再起動後の声"].tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        let quote=app.buttons["ManualDialogueCandidate-0"];quote.tap();app.buttons["ManualDialogueAssign"].tap();app.buttons["話者: 再起動後の声"].tap()
        XCTAssertTrue(quote.label.contains("再起動後の声"));app.terminate();app.launch()
        let search=app.searchFields["SpeakerSettingsSearch"];XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("再起動後")
        let restored=app.cells["SpeakerSummary-"+id];XCTAssertTrue(restored.waitForExistence(timeout:5));XCTAssertEqual(restored.label,"再起動後の声")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@",id)).count,0)
        app.buttons["キャンセル"].tap();app.buttons["台詞割当（検証）"].tap()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].label.contains("再起動後の声"))
        app.buttons["人物・声"].tap();XCTAssertTrue(app.cells.containing(.staticText,identifier:"声登録の検証人物").firstMatch.staticTexts["再起動後の声"].exists)
        screenshot("speaker-display-name-after-restart-assignments")
        app.terminate();app.launchArguments.append("-SpeakerDisplayNamePersistenceCleanup");app.launch();app.terminate()
    }

    func testSpeakerDisplayNameRenamePreservesLegacyIDAndFiltering() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsSummaryTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let search=app.searchFields["SpeakerSettingsSearch"];XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("話者2")
        let target=app.cells["SpeakerSummary-話者2"];XCTAssertTrue(target.waitForExistence(timeout:5));reveal(target,in:app);target.tap()
        let originalY=target.frame.minY
        let rename=app.cells["RenameSpeaker-話者2"];reveal(rename,in:app);rename.tap()
        let input=app.textFields.firstMatch;XCTAssertTrue(input.waitForExistence(timeout:5));replace(input,text:"改名した話者30")
        app.buttons["保存"].firstMatch.tap()
        expectation(for:NSPredicate(format:"label == %@","改名した話者30"),evaluatedWith:target);waitForExpectations(timeout:5)
        XCTAssertTrue((target.value as? String ?? "").contains("登録済みの声A"))
        XCTAssertEqual(search.value as? String,"話者2")
        XCTAssertEqual(target.frame.minY,originalY,accuracy:2)
        reveal(target,in:app,upward:false);target.tap()
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:target);waitForExpectations(timeout:5)
        search.tap();search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:3)+"改名した")
        XCTAssertTrue(target.waitForExistence(timeout:5));target.tap();reveal(rename,in:app);rename.tap()
        let second=app.textFields.firstMatch;XCTAssertTrue(second.waitForExistence(timeout:5));replace(second,text:"話者10");app.buttons["保存"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["同じ表示名の発話設定が存在します。"].waitForExistence(timeout:5));app.buttons["OK"].firstMatch.tap()
        XCTAssertEqual(target.label,"改名した話者30")
        reveal(rename,in:app);rename.tap()
        let empty=app.textFields.firstMatch;XCTAssertTrue(empty.waitForExistence(timeout:5));replace(empty,text:"");app.buttons["保存"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["表示名を入力してください。"].waitForExistence(timeout:5));app.buttons["OK"].firstMatch.tap()
        XCTAssertEqual(target.label,"改名した話者30")
        screenshot("speaker-display-name-renamed-stable-id")
    }

    func testSpeakerSummaryChildVoiceSelectionPreservesQuery() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsSummaryTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let search=app.searchFields["SpeakerSettingsSearch"];XCTAssertTrue(search.waitForExistence(timeout:5))
        search.tap();search.typeText("ひかり")
        let target=app.cells["SpeakerSummary-話者10"];XCTAssertTrue(target.waitForExistence(timeout:5));reveal(target,in:app);target.tap()
        let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        if !app.buttons["IrodoriStartGeneration"].waitForExistence(timeout:5) { screenshot("speaker-child-navigation-failure");print(app.debugDescription);XCTFail("Voice library must open");return }
        let librarySearch=app.searchFields.firstMatch;librarySearch.tap();librarySearch.typeText("登録済みの声B")
        registeredVoiceRow("登録済みの声B", in: app).buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriSelect-")).firstMatch.tap()
        XCTAssertTrue(entry.waitForExistence(timeout:5));XCTAssertTrue(entry.staticTexts["登録済みの声B"].exists)
        XCTAssertEqual(search.value as? String,"ひかり")
        XCTAssertTrue(target.exists);XCTAssertFalse(app.cells["SpeakerSummary-話者2"].exists)
        screenshot("speaker-summary-return-with-query")
        entry.tap();XCTAssertTrue(app.buttons["IrodoriStartGeneration"].waitForExistence(timeout:5));closeLibrary(app)
        XCTAssertTrue(entry.waitForExistence(timeout:5));XCTAssertEqual(search.value as? String,"ひかり")
    }

    func testSpeakerSummarySearchReusesMetadata300() throws {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsPerformanceTesting","-SpeakerSettingsFixtureCount","300","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let profile=app.staticTexts["SpeakerSettingsProfile"]
        XCTAssertTrue(profile.waitForExistence(timeout:10))
        expectation(for:NSPredicate(format:"value CONTAINS %@","\"searchReady\":true"),evaluatedWith:profile);waitForExpectations(timeout:20)
        func payload() throws -> [String:Any] {try XCTUnwrap(JSONSerialization.jsonObject(with:Data((profile.value as? String ?? "").utf8)) as? [String:Any])}
        let before=try payload()
        let search=app.searchFields["SpeakerSettingsSearch"];search.tap();search.typeText("missing")
        search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:7)+"性能")
        search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:2))
        let after=try payload(), calls=try XCTUnwrap(after["calls"] as? [String:Int])
        XCTAssertEqual(calls["systemVoiceInventory"],1);XCTAssertEqual(calls["formConstructionInclusive"],1)
        XCTAssertEqual(after["allConstructedRows"] as? Int,before["allConstructedRows"] as? Int)
        XCTAssertEqual(after["expanded"] as? Int,0)
        print("SPEAKER_SEARCH_PROFILE "+(profile.value as? String ?? ""))
        screenshot("speaker-summary-search-300")
    }

    func testIndividualSystemFallbackEnglishExplanation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriFallbackTesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let summary = app.cells["SpeakerSummary-UI検証話者"]
        XCTAssertTrue(summary.waitForExistence(timeout: 20)); summary.tap()
        let entry = app.cells["IrodoriFallbackEntry-UI検証話者"]
        reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.navigationBars["Fallback system voice"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Unavailable or different-language voice (choice retained)"].exists)
        XCTAssertTrue(app.cells["IrodoriFallbackInherit"].exists)
        screenshot("individual-system-fallback-English")
    }
    func testIndividualSystemFallbackSelectPreviewAndClearPreservePrimaryVoice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriFallbackTesting", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let entry = app.cells["IrodoriFallbackEntry-UI検証話者"]
        reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.navigationBars["代替のシステム音声"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["未取得または言語が異なる音声（保存値を保持）"].exists)
        XCTAssertFalse(app.staticTexts["VOICEVOX"].exists)
        let voice = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriFallbackVoice-")).firstMatch
        XCTAssertTrue(voice.waitForExistence(timeout: 10))
        reveal(voice, in: app); voice.tap()
        let preview = app.cells["IrodoriFallbackPreview"]
        reveal(preview, in: app, upward: false); preview.tap()
        screenshot("individual-system-fallback-selected")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["代替の検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "primaryUnchanged=true,empty=false,instancesSeparated=true,samePolicyReused=true")).firstMatch.exists)
        app.buttons["閉じる"].tap()
        reveal(entry, in: app); entry.tap()
        let inherit = app.cells["IrodoriFallbackInherit"]
        reveal(inherit, in: app); inherit.tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["代替の検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "primaryUnchanged=true,empty=true")).firstMatch.exists)
        screenshot("individual-system-fallback-cleared")
    }
    func testDownloadedModelNameCancelCurrentProtectionAndUnusedDeletion() {
        let app = launch(modelManagement: true); openModelList(app)
        let unusedID = "irodori-small-mf-v4.1-q5_k", currentID = "irodori-small-mf-v4.1-q4_k"
        openModelInfo(unusedID, app)
        let unused = app.buttons["IrodoriModelDelete-" + unusedID]; reveal(unused, in: app); unused.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Q5_K")).firstMatch.exists)
        screenshot("model-delete-always-confirms")
        app.alerts.buttons["取り消す"].tap(); XCTAssertTrue(unused.exists)
        app.navigationBars.buttons["閉じる"].tap()
        openModelInfo(currentID, app)
        let current = app.buttons["IrodoriModelDelete-" + currentID]; reveal(current, in: app); current.tap(); app.alerts.buttons["削除"].tap()
        let rejected = app.alerts["操作を完了できませんでした"]
        XCTAssertTrue(rejected.waitForExistence(timeout: 5))
        XCTAssertTrue(rejected.staticTexts.allElementsBoundByIndex.contains { $0.label.hasPrefix("削除できませんでした") })
        rejected.buttons["OK"].tap()
        openModelInfo(unusedID, app)
        reveal(unused, in: app); unused.tap(); app.alerts.buttons["削除"].tap()
        let deleted = app.staticTexts["IrodoriModelStatus"]; reveal(deleted, in: app)
        XCTAssertTrue(deleted.label.hasPrefix("取得済みモデルと再開用一時ファイルを削除しました"))
        let available = app.buttons["IrodoriModelChoose-" + unusedID]
        XCTAssertTrue(available.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["IrodoriModelChoose-" + currentID].exists)
        screenshot("legacy-model-stays-hidden-after-deletion")
    }
    func testVerifiedModelCatalogShowsTermsWithoutStartingDownload() {
        let app = launch(); openModelList(app)
        let v5 = app.buttons["IrodoriModelChoose-irodori-small-v5-q4_k"]
        let pdd4 = app.buttons["IrodoriModelChoose-irodori-small-pdd4-v5-q8_0"]
        let pdd2 = app.buttons["IrodoriModelChoose-irodori-small-pdd2-v5-q8_0"]
        reveal(pdd4, in: app); XCTAssertTrue(pdd4.exists)
        XCTAssertTrue(pdd4.label.contains("おすすめ"))
        reveal(pdd2, in: app); XCTAssertTrue(pdd2.exists)
        XCTAssertTrue(pdd2.label.contains("読み方が不自然になる可能性が高まります"))
        reveal(v5, in: app); XCTAssertTrue(v5.exists)
        XCTAssertFalse(app.buttons["IrodoriModelChoose-irodori-small-mf-v5-q8_0"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriModelChoose-irodori-small-mf-v4.1-")).firstMatch.exists)
        screenshot("pdd-and-standard-model-options")
        reveal(v5, in: app, upward: false); v5.tap()
        XCTAssertTrue(app.navigationBars["モデルの利用条件"].waitForExistence(timeout: 5))
        screenshot("model-terms-before-download")
        let cancel = app.buttons["取り消す"]; reveal(cancel, in: app); cancel.tap()
        XCTAssertTrue(app.navigationBars["音声モデルを取得・選択"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["取得を中断"].exists)
    }
    private func openModelList(_ app: XCUIApplication, english: Bool = false) {
        open(app)
        let settings = app.buttons["主モデルの設定を確認"]; reveal(settings, in: app, upward: false); settings.tap()
        let catalog = app.buttons["IrodoriModelsEntry"]; reveal(catalog, in: app); catalog.tap()
        XCTAssertTrue(app.navigationBars[english ? "Download and select a voice model" : "音声モデルを取得・選択"].waitForExistence(timeout: 5))
    }
    private func openModelInfo(_ id: String, _ app: XCUIApplication, upward: Bool = false) {
        let info = app.buttons["IrodoriModelInfo-" + id]; reveal(info, in: app, upward: upward); info.tap()
        XCTAssertTrue(app.navigationBars["モデルの情報"].waitForExistence(timeout: 5))
    }
    func testPalettePlacementJapanese() { checkPalettePlacement(english: false) }
    func testPalettePlacementEnglish() { checkPalettePlacement(english: true) }
    private func checkPalettePlacement(english: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-ReaderAudioColorsTesting", "-ReaderAudioColorsPlacementTesting", "-PreGeneratedAudioSettingsTesting", UUID().uuidString, "-AppleLanguages", english ? "(en)" : "(ja)"]
        app.launch()
        let top = app.buttons["ReaderAudioColorsToggle"], bottom = app.buttons["ReaderAudioColorsBottomToggle"]
        XCTAssertTrue(app.buttons["Fixture top placement"].waitForExistence(timeout: 15))
        XCTAssertFalse(top.exists); XCTAssertFalse(bottom.exists)
        func setting(_ button: String, enabled: Bool) {
            app.buttons[button].tap()
            let toggle = app.switches["ReaderAudioColorsSetting"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            screenshot(button + (english ? "-en" : "-ja"))
            XCTAssertEqual(toggle.value as? String, enabled ? "1" : "0")
            toggle.tap()
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        setting("Fixture top placement", enabled: false)
        XCTAssertTrue(top.waitForExistence(timeout: 5)); XCTAssertFalse(bottom.exists)
        setting("Fixture bottom placement", enabled: false)
        XCTAssertTrue(bottom.waitForExistence(timeout: 5))
        top.tap(); XCTAssertEqual(bottom.value as? String, english ? "On" : "表示")
        bottom.tap(); XCTAssertEqual(top.value as? String, english ? "Off" : "非表示")
        screenshot("palette-placement-both-enabled")
        // Reopen proves persistence; changing one display list does not change the other.
        setting("Fixture top placement", enabled: true)
        XCTAssertFalse(top.exists); XCTAssertTrue(bottom.exists)
        setting("Fixture bottom placement", enabled: true)
        XCTAssertFalse(bottom.exists)
        screenshot("palette-placement-both-hidden")
    }
    private enum ReaderColorRoute: String { case direct, overflow }
    private enum ReaderColorControlError: Error { case unavailable, unexpectedDirect, unavailableMenuItem }

    @discardableResult
    private func tapReaderColorControl(in app: XCUIApplication, english: Bool, requireOverflow: Bool) throws -> ReaderColorRoute {
        let direct = app.buttons["ReaderAudioColorsToggle"]
        let more = app.buttons[english ? "Show hidden menu items" : "隠れたメニュー項目を表示する"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(block: { _, _ in
            (direct.exists && direct.isHittable) || (more.exists && more.isHittable)
        }), object: app)
        guard XCTWaiter.wait(for: [ready], timeout: 15) == .completed else {
            XCTFail("Neither the reader color button nor its overflow menu is reachable.\n" + app.debugDescription)
            throw ReaderColorControlError.unavailable
        }
        let route: ReaderColorRoute
        if direct.exists && direct.isHittable {
            guard !requireOverflow else {
                XCTFail("The overflow-specific fixture unexpectedly exposes the color button directly.")
                throw ReaderColorControlError.unexpectedDirect
            }
            guard direct.isEnabled else {
                XCTFail("The visible color button is disabled.")
                throw ReaderColorControlError.unavailable
            }
            direct.tap(); route = .direct
        } else {
            guard more.exists && more.isHittable && more.isEnabled else {
                XCTFail("The reader overflow menu is not operable.")
                throw ReaderColorControlError.unavailable
            }
            more.tap()
            let action = app.buttons[english ? "Color audio readiness" : "音声の生成状況を色で表示"]
            guard action.waitForExistence(timeout: 5), action.isHittable, action.isEnabled else {
                XCTFail("The color action is missing or disabled in the reader overflow menu.\n" + app.debugDescription)
                throw ReaderColorControlError.unavailableMenuItem
            }
            action.tap(); route = .overflow
        }
        print("READER_COLOR_ROUTE mode=\(requireOverflow ? "forced" : "adaptive") route=\(route.rawValue) width=\(Int(app.frame.width)) language=\(english ? "en" : "ja")")
        return route
    }

    func testReaderColorsDynamic() throws { try checkReaderColors(english: false) }
    func testReaderColorsEnglishDark() throws { try checkReaderColors(english: true) }
    func testReaderColorsAdaptivePlacement() throws { try checkReaderColors(english: false, crowded: true) }
    func testReaderColorsOverflow() throws { try checkReaderColors(english: false, requireOverflow: true) }
    func testReaderColorsOverflowEnglish() throws { try checkReaderColors(english: true, requireOverflow: true) }
    private func checkReaderColors(english: Bool, crowded: Bool = false, requireOverflow: Bool = false) throws {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-ReaderAudioColorsTesting", "-PreGeneratedAudioSettingsTesting", UUID().uuidString, "-AppleLanguages", english ? "(en)" : "(ja)"]
        if requireOverflow { app.launchArguments.append("-ReaderAudioColorsOverflowTesting") }
        else if crowded { app.launchArguments.append("-ReaderAudioColorsCrowdedTesting") }
        app.launch()
        let probe = app.staticTexts["ReaderColorsProbe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 15))
        func pressToggle() throws {
            let route = try tapReaderColorControl(in: app, english: english, requireOverflow: requireOverflow)
            if requireOverflow { XCTAssertEqual(route, .overflow) }
        }
        func wait(_ fragment: String) {
            let predicate = NSPredicate(format: "label CONTAINS %@", fragment)
            expectation(for: predicate, evaluatedWith: probe); waitForExpectations(timeout: 8)
        }
        wait("colors=00000")
        app.buttons["Fixture select"].tap(); try pressToggle(); wait("colors=00010")
        app.buttons["Fixture generate A"].tap(); wait("colors=10010")
        app.buttons["Fixture generate B"].tap(); wait("colors=11010")
        XCTAssertTrue(probe.label.contains("selection=4:5"))
        screenshot("reader-colors-ready-speakers")
        app.buttons["Fixture dark"].tap(); screenshot("reader-colors-dark")
        app.buttons["Fixture evict A"].tap(); wait("colors=01010")
        app.buttons["Fixture delete B"].tap(); wait("colors=00010")
        try pressToggle(); wait("colors=00000")
        XCTAssertTrue(probe.label.contains("selection=4:5")); screenshot("reader-colors-off-restored")
    }
    func testReaderExhaustionStopsAndRestarts() { checkReaderStop(english: false) }
    func testReaderExhaustionStopsAndRestartsEnglish() { checkReaderStop(english: true) }
    private func checkReaderStop(english: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriReaderStopTesting", "-PreGeneratedAudioSettingsTesting", UUID().uuidString, "-AppleLanguages", english ? "(en)" : "(ja)"]
        app.launch()
        let speak = english ? "Speak" : "再生", stop = english ? "Stop" : "停止"
        let native = app.buttons["NativeReaderPlay"], web = app.buttons["WebReaderPlay"]
        XCTAssertTrue(native.waitForExistence(timeout: 15))
        app.buttons["Fixture exhaust"].tap()
        let probe = app.staticTexts["ReaderStopProbe"]
        XCTAssertTrue(probe.label.contains("playing=false,position=7,announcements=1,pending=true"))
        for id in ["NativeReaderPlay", "NativeReaderBottomPlay", "WebReaderPlay", "WebReaderBottomPlay"] { XCTAssertEqual(app.buttons[id].label, speak) }
        app.buttons["Fixture foreground"].tap(); app.buttons["Fixture duplicate"].tap()
        XCTAssertTrue(probe.label.contains("announcements=1")); XCTAssertEqual(web.label, speak)
        screenshot("reader-stopped-while-announcement")
        native.tap()
        XCTAssertTrue(probe.label.contains("playing=true,position=7,announcements=1,pending=false"))
        for id in ["NativeReaderPlay", "NativeReaderBottomPlay", "WebReaderPlay", "WebReaderBottomPlay"] { XCTAssertEqual(app.buttons[id].label, stop) }
        app.buttons["Fixture stop"].tap(); XCTAssertEqual(native.label, speak)
        screenshot("reader-manual-stop-after-restart")
    }
    func testGlobalPolicyReturnUpdatesOnlyIndividualVoiceExplanationJapanese() { checkGlobalPolicyReturn(english: false, largeText: false) }
    func testGlobalPolicyReturnEnglish() { checkGlobalPolicyReturn(english: true, largeText: false) }
    func testGlobalPolicyNarrowAccessibilityText() { checkGlobalPolicyReturn(english: false, largeText: true) }
    private func checkGlobalPolicyReturn(english: Bool, largeText: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriFallbackTesting", "-IrodoriPolicyTesting", "-AppleLanguages", english ? "(en)" : "(ja)", "-AppleLocale", english ? "en_US" : "ja_JP"]
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        let summary = app.cells["SpeakerSummary-UI検証話者"]
        if summary.waitForExistence(timeout: 15), !app.cells["IrodoriFallbackEntry-UI検証話者"].exists { summary.tap() }
        let entry = app.cells["IrodoriFallbackEntry-UI検証話者"]; reveal(entry, in: app)
        let warning = english ? "Reading is currently set to stop when audio cannot be generated." : "現在は、音声を生成できないときに停止する設定です。"
        XCTAssertTrue(entry.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch.exists)
        if largeText { XCTAssertGreaterThan(entry.frame.height, 250) }
        let y = entry.frame.minY, height = entry.frame.height
        screenshot(largeText ? "fallback-policy-AX-stop" : "fallback-policy-stop")
        app.buttons["IrodoriPolicySettings"].tap()
        let policy = app.buttons["IrodoriUnavailablePolicy"]; reveal(policy, in: app); policy.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        screenshot(largeText ? "policy-choice-AX-dialog" : "policy-choice-dialog")
        let cancelPolicy = app.alerts.buttons[english ? "Cancel" : "キャンセル"]
        if cancelPolicy.exists {
            cancelPolicy.tap()
            XCTAssertTrue(policy.label.contains(english ? "Stop reading" : "読み上げを停止する"))
            policy.tap()
        }
        app.alerts.buttons[english ? "Read using a system voice" : "システム音声で読み上げる"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertFalse(entry.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch.exists)
        let shift = entry.frame.minY - y, shrink = height - entry.frame.height
        print("POLICY_ROW_GEOMETRY shift=\(shift) shrink=\(shrink)")
        // At the bottom, removing the warning shortens content and UIKit clamps by that height.
        XCTAssertTrue(abs(shift) <= 8 || abs(shift - shrink) <= 8)
        screenshot(largeText ? "fallback-policy-AX-system" : "fallback-policy-system")
        app.buttons["IrodoriPolicySettings"].tap()
        reveal(policy, in: app); policy.tap()
        app.alerts.buttons[english ? "Stop reading" : "読み上げを停止する"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(entry.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch.exists)
        // Selecting stop must preserve the individual voice and primary ID.
        app.buttons["代替の検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "primaryUnchanged=true,empty=false")).firstMatch.exists)
        app.buttons["閉じる"].tap()
    }
    func testFirstModelDownloadSelectsAndUpdatesVoiceCreationOnReturn() {
        let app = launch(modelFlow: true, missingModel: true)
        open(app)
        let notice = app.staticTexts["IrodoriModelSetupNotice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(notice.isHittable)
        let link = app.buttons["IrodoriModelSetupLink"]; reveal(link, in: app, upward: false); link.tap()
        let models = app.buttons["IrodoriModelsEntry"]; XCTAssertTrue(models.waitForExistence(timeout: 5)); models.tap()
        let q4 = app.buttons["IrodoriModelChoose-irodori-small-v5-q4_k"]; reveal(q4, in: app); q4.tap()
        let agree = app.buttons["IrodoriModelAgreeDownload"]; reveal(agree, in: app); agree.tap()
        let selected = app.buttons.matching(identifier: "IrodoriModelChoose-irodori-small-v5-q4_k").matching(NSPredicate(format: "label CONTAINS %@", "使用中")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 15))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["説明から声を作る"].waitForExistence(timeout: 5))
        XCTAssertTrue(notice.waitForNonExistence(timeout: 10))
        screenshot("first-model-selected-voice-ready")
    }
    func testMissingModelNoticeEnglishLargeText() {
        let app = launch(english: true, largeText: true, missingModel: true)
        let entry = app.cells["IrodoriVoiceEntry"]
        if !entry.exists { app.cells["SpeakerSummary-UI検証話者"].tap() }
        reveal(entry, in: app); entry.tap()
        let add = app.buttons["IrodoriStartGeneration"]; XCTAssertTrue(add.waitForExistence(timeout: 5)); add.tap()
        let notice = app.staticTexts["IrodoriModelSetupNotice"]; reveal(notice, in: app)
        XCTAssertTrue(notice.exists)
        let link = app.buttons["IrodoriModelSetupLink"]; reveal(link, in: app)
        XCTAssertTrue(link.isHittable); XCTAssertTrue(notice.label.contains("main model"))
        screenshot("missing-model-English-AX")
    }
    func testVoiceGenerationKeyboardCanDismissAndRetainsTextAcrossFocusAndRotation() {
        let app = launch(); open(app)
        let caption = app.descendants(matching: .any).matching(identifier: "IrodoriGenerationCaption").firstMatch
        reveal(caption, in: app); caption.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        caption.typeText("追加の説明\n二行目")
        let dismiss = app.buttons["IrodoriDismissKeyboard"]; XCTAssertTrue(dismiss.isHittable); dismiss.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let saved = caption.value as? String
        let seed = app.textFields["IrodoriGenerationSeed"]; reveal(seed, in: app); seed.tap()
        seed.typeText("2")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5)); dismiss.tap()
        XCUIDevice.shared.orientation = .portrait
        reveal(caption, in: app, upward: false)
        XCTAssertEqual(caption.value as? String, saved)
        let setup = app.buttons["IrodoriModelSetupLink"]; reveal(setup, in: app, upward: false); setup.tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(caption, in: app)
        XCTAssertEqual(caption.value as? String, saved)
        let generate = app.buttons["IrodoriGenerateVoice"]; reveal(generate, in: app)
        XCTAssertTrue(generate.isHittable)
        reveal(caption, in: app, upward: false); caption.tap(); app.swipeUp(); reveal(generate, in: app)
        XCTAssertTrue(generate.isHittable)
        dismiss.tap()
        screenshot("voice-keyboard-dismissed-and-generate-reachable")
    }
    func testModelDownloadAndAdoptionAreSeparateWithFakeTransport() {
        let app = launch(modelFlow: true); openModelList(app)
        let q4 = app.buttons["IrodoriModelChoose-irodori-small-v5-q4_k"]
        reveal(q4, in: app); q4.tap()
        let agree = app.buttons["IrodoriModelAgreeDownload"]; reveal(agree, in: app); agree.tap()
        let downloaded = app.buttons.matching(identifier: "IrodoriModelChoose-irodori-small-v5-q4_k").matching(NSPredicate(format: "label CONTAINS %@", "取得済み")).firstMatch
        XCTAssertTrue(downloaded.waitForExistence(timeout: 15))
        XCTAssertFalse(downloaded.label.contains("使用中")); screenshot("model-downloaded-not-selected")
        downloaded.tap()
        let selected = app.buttons.matching(identifier: "IrodoriModelChoose-irodori-small-v5-q4_k").matching(NSPredicate(format: "label CONTAINS %@", "使用中")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10)); screenshot("model-explicitly-selected")
    }
    func testAdvancedManualImportCanBeCancelled() {
        let app = launch(); openModelList(app)
        let importer = app.buttons["IrodoriManualModelImport"]; reveal(importer, in: app); importer.tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["キャンセル", "取り消す", "Cancel"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8)); screenshot("catalog-bottom-import-file-picker")
        cancel.tap()
        XCTAssertTrue(app.navigationBars["音声モデルを取得・選択"].waitForExistence(timeout: 5))
    }
    func testModelCatalogEnglishAccessibilityLayout() {
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriDirectSettingsTesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let entry = app.buttons["IrodoriModelsEntry"]; reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.navigationBars["Download and select a voice model"].waitForExistence(timeout: 5))
        let q4 = app.buttons["IrodoriModelChoose-irodori-small-v5-q4_k"]; reveal(q4, in: app)
        screenshot("model-list-English-AX")
        let info = app.buttons["IrodoriModelInfo-irodori-small-v5-q4_k"]; reveal(info, in: app); info.tap()
        XCTAssertTrue(app.navigationBars["Model information"].waitForExistence(timeout: 5)); screenshot("model-info-English-AX")
    }

}

final class PreGeneratedAudioSettingsUITests: XCTestCase {
    private func reveal(_ text: String, _ app: XCUIApplication) -> XCUIElement {
        let element = app.staticTexts[text].firstMatch
        let button = app.buttons[text].firstMatch
        for _ in 0..<22 {
            if element.exists && element.isHittable { return element }
            if button.exists && button.isHittable { return button }
            app.swipeUp()
        }
        XCTFail("Missing settings row: " + text)
        return element
    }
    private func shot(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name; image.lifetime = .keepAlways; add(image)
    }
    private func launch(temporaryOnly: Bool = false, english: Bool = false, largeText: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-PreGeneratedAudioSettingsTesting", UUID().uuidString, "-AppleLanguages", english ? "(en)" : "(ja)", "-AppleLocale", english ? "en_US" : "ja_JP"]
        if temporaryOnly { app.launchArguments.append("-PreGeneratedAudioTemporaryOnly") }
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        XCTAssertTrue(app.buttons["検証状態"].waitForExistence(timeout: 20))
        return app
    }
    private func back(_ app: XCUIApplication) { app.navigationBars.buttons.element(boundBy: 0).tap() }
    func testSharedSettingsInheritanceEngineRoutesAndLicense() {
        let app = launch()
        app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "lead=30,behind=20,limit=4096,free=1024,stores=false")).firstMatch.exists)
        app.buttons["閉じる"].tap()
        reveal("事前生成音声の管理", app).tap()
        XCTAssertTrue(app.navigationBars["事前生成音声の管理"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["30分"].exists)
        XCTAssertTrue(app.staticTexts["20分"].exists)
        shot("common-generated-audio-settings")
        reveal("作り置き分の容量上限", app).tap()
        XCTAssertTrue(app.pickerWheels.firstMatch.waitForExistence(timeout: 3))
        app.pickerWheels.firstMatch.adjust(toPickerWheelValue: "8GB")
        app.toolbars.buttons.firstMatch.tap()
        back(app)
        app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "limit=8192")).firstMatch.exists)
        app.buttons["閉じる"].tap()
        reveal("Irodori-TTSの設定", app).tap()
        XCTAssertTrue(app.navigationBars["Irodori-TTSの設定"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["全体設定の参照音声を取り込む"].exists)
        XCTAssertFalse(app.textViews.firstMatch.exists)
        app.buttons["IrodoriUnavailablePolicy"].tap()
        app.alerts.buttons["システム音声で読み上げる"].tap()
        shot("irodori-model-settings")
        reveal("音声モデルを取得・選択", app).tap()
        XCTAssertTrue(app.navigationBars["音声モデルを取得・選択"].waitForExistence(timeout: 5))
        shot("irodori-model-terms")
        back(app)
        reveal("事前生成音声の管理", app).tap()
        XCTAssertTrue(app.staticTexts["作り置き分の容量上限"].waitForExistence(timeout: 5))
        reveal("事前生成音声の確認と削除", app).tap()
        XCTAssertTrue(app.navigationBars["事前生成音声の確認と削除"].waitForExistence(timeout: 5))
        shot("common-manager-from-irodori")
        back(app); back(app); back(app)
        app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "legacy=true,fallback=true")).firstMatch.exists)
        app.buttons["閉じる"].tap()
        // The VOICEVOX entry is immediately above Irodori on the same Settings screen.
        app.swipeDown()
        reveal("VOICEVOXの設定", app).tap()
        XCTAssertTrue(app.navigationBars["VOICEVOXの設定"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["読み上げ中に作り足す下限"].exists)
        shot("voicevox-engine-settings")
        reveal("事前生成音声の管理", app).tap()
        XCTAssertTrue(app.navigationBars["事前生成音声の管理"].waitForExistence(timeout: 5))
    }
    func testOrdinaryIrodoriSettingsHasNoDiagnosticsControls() {
        let app = launch()
        reveal("Irodori-TTSの設定", app).tap()
        for _ in 0..<5 { app.swipeUp() }
        XCTAssertFalse(app.switches["Irodoriの入力全文を診断ログへ記録"].exists)
        XCTAssertFalse(app.buttons["診断ログを表示"].exists)
        XCTAssertFalse(app.buttons["Irodori-TTSの計測ログを共有"].exists)
        XCTAssertFalse(app.staticTexts["詳細診断"].exists)
        shot("irodori-settings-no-debug-controls")
    }
    func testEnglishSharedAndIrodoriSettings() {
        let app = launch(english: true)
        reveal("Manage pre-generated audio", app).tap()
        XCTAssertTrue(app.navigationBars["Manage pre-generated audio"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Prepared speech storage limit"].exists)
        shot("common-settings-English")
        back(app)
        reveal("Irodori-TTS settings", app).tap()
        XCTAssertTrue(app.staticTexts["Download and select a voice model"].waitForExistence(timeout: 5))
        shot("irodori-settings-English")
        XCTAssertFalse(app.buttons["speech.cpp license"].exists)
    }
    func testTemporaryOnlyAndEmptyDeletionAreSafe() {
        let app = launch(temporaryOnly: true)
        reveal("事前生成音声の管理", app).tap(); reveal("事前生成音声の確認と削除", app).tap()
        for _ in 0..<2 {
            app.cells["RemoveAllTemporaryAudio"].tap()
            app.buttons["削除"].tap()
            XCTAssertTrue(app.cells["PreGeneratedTemporarySummary"].staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "0.0分")).firstMatch.waitForExistence(timeout: 5))
        }
        shot("temporary-only-then-empty")
        back(app); back(app); app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "prepared=0,temporary=0,enabled=true,voice=true")).firstMatch.exists)
    }
    func testTemporaryDeletionEnglishAccessibility() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-PreGeneratedAudioSettingsTesting", UUID().uuidString, "-PreGeneratedAudioTemporaryOnly", "-PreGeneratedAudioDirectManageTesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Manage pre-generated speech"].waitForExistence(timeout: 15))
        let remove = app.cells["RemoveAllTemporaryAudio"]
        for _ in 0..<12 { if remove.isHittable { break }; app.swipeUp() }
        remove.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Explicitly prepared speech")).firstMatch.waitForExistence(timeout: 5))
        shot("temporary-delete-English-AX-confirm")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(remove.exists)
    }
    func testTemporaryDeletionPreservesPreparedAndIgnoresSearchFilter() {
        let app = launch()
        reveal("事前生成音声の管理", app).tap(); reveal("事前生成音声の確認と削除", app).tap()
        let remove = app.cells["RemoveAllTemporaryAudio"]; XCTAssertTrue(remove.waitForExistence(timeout: 5)); remove.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "明示的に生成した保存分")).firstMatch.exists)
        shot("temporary-delete-confirm-preserves-prepared")
        app.buttons["キャンセル"].tap()
        let search = app.searchFields.firstMatch
        if search.exists { search.tap(); search.typeText("no-matching-novel") }
        remove.tap(); app.buttons["削除"].tap()
        let summary = app.cells["PreGeneratedTemporarySummary"]
        XCTAssertTrue(summary.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "0.0分")).firstMatch.waitForExistence(timeout: 5))
        shot("temporary-deleted-prepared-kept")
        back(app); back(app)
        app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "prepared=1,temporary=0,enabled=true,voice=true")).firstMatch.exists)
    }
    func testTemporaryOnlyDeleteCancelAndConfirmPreserveVoice() {
        let app = launch(temporaryOnly: true)
        reveal("事前生成音声の管理", app).tap()
        reveal("事前生成音声の確認と削除", app).tap()
        reveal("事前生成音声を全て削除する", app).tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "作り置き・一時分")).firstMatch.waitForExistence(timeout: 3))
        shot("generated-audio-delete-confirmation")
        app.buttons["キャンセル"].tap()
        back(app); back(app)
        app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "prepared=0,temporary=1,enabled=true,voice=true")).firstMatch.exists)
        app.buttons["閉じる"].tap()
        reveal("事前生成音声の管理", app).tap()
        reveal("事前生成音声の確認と削除", app).tap()
        reveal("事前生成音声を全て削除する", app).tap()
        app.buttons["OK"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "事前生成音声はありません。")).firstMatch.waitForExistence(timeout: 5))
        back(app); back(app)
        app.buttons["検証状態"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "prepared=0,temporary=0,enabled=false,voice=true")).firstMatch.exists)
        shot("generated-audio-delete-isolated-result")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testWebPageSearchJapaneseNarrow() { checkWebPageSearch(english: false, extra: []) }
    func testWebPageSearchEnglishVertical() { checkWebPageSearch(english: true, extra: ["-WebSearchVertical"]) }
    func testWebPageSearchUpperOverflow() { checkWebPageSearch(english: false, extra: ["-WebSearchTopOverflow"]) }
    func testWebPageSearchBottomOverflow() { checkWebPageSearch(english: false, extra: ["-WebSearchBottomOverflow"]) }
    private func checkWebPageSearch(english: Bool, extra: [String]) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-WebPageSearchTesting", "-AppleLanguages", english ? "(en)" : "(ja)"] + extra
        app.launch()
        XCTAssertTrue(app.navigationBars["Search ready"].waitForExistence(timeout: 15))
        let top = app.buttons["PageSearchToggle"], bottom = app.buttons["PageSearchBottomToggle"]
        let overflowTop = extra.contains("-WebSearchTopOverflow"), overflowBottom = extra.contains("-WebSearchBottomOverflow")
        func open(bottomBar: Bool) {
            if bottomBar ? overflowBottom : overflowTop {
                let more = bottomBar ? app.buttons["ReaderBottomOverflow"] :
                    app.buttons[english ? "Show hidden menu items" : "隠れたメニュー項目を表示する"]
                // The fixture has exactly one overflowing bar in these cases.
                XCTAssertTrue(more.firstMatch.waitForExistence(timeout: 5)); more.firstMatch.tap()
                let menuAction = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@ AND identifier != %@", english ? "Search within the page" : "ページ内を検索", "PageSearchToggle", "PageSearchBottomToggle")).firstMatch
                XCTAssertTrue(menuAction.waitForExistence(timeout: 5)); menuAction.tap()
            } else { (bottomBar ? bottom : top).tap() }
            XCTAssertTrue(app.textFields["PageSearchField"].waitForExistence(timeout: 5))
        }
        open(bottomBar: false)
        let field = app.textFields["PageSearchField"]
        field.tap(); field.typeText("needle")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.buttons["PageSearchNext"].tap()
        let status = app.staticTexts["PageSearchStatus"]
        func count(_ text: String) {
            let predicate = NSPredicate(format: "label BEGINSWITH %@", text)
            expectation(for: predicate, evaluatedWith: status); waitForExpectations(timeout: 5)
        }
        count("1 / 2"); XCTAssertFalse(app.keyboards.firstMatch.exists)
        screenshot("web-page-search-first" + (english ? "-en" : "-ja") + extra.joined())
        app.buttons["PageSearchNext"].tap(); count("2 / 2")
        app.buttons["PageSearchPrevious"].tap(); count("1 / 2")
        XCTAssertTrue(app.buttons["PageSearchClose"].isHittable)
        app.buttons["PageSearchClose"].tap(); XCTAssertFalse(field.exists)
        open(bottomBar: true); XCTAssertEqual(field.value as? String, "needle")
        app.buttons["PageSearchNext"].tap(); count("1 / 2")
        app.buttons["PageSearchFixtureChapter"].tap()
        XCTAssertFalse(field.exists)
        XCTAssertTrue(app.navigationBars["New chapter ready"].waitForExistence(timeout: 5))
        open(bottomBar: false); app.buttons["PageSearchNext"].tap(); count("0 / 0")
        app.buttons["PageSearchClose"].tap()
        screenshot("web-page-search-new-chapter" + extra.joined())
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testFTShowsWhileNativeTokenActiveAndSurvivesOverlappingJobs() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-ActivityIndicatorVisualUITesting", "-UITestingAllowRotation"]; app.launch()
        app.buttons["IndicatorStartA"].tap()
        let state = app.staticTexts["IndicatorVisualState"]
        expectation(for: NSPredicate(format: "label CONTAINS %@", "active=1"), evaluatedWith: state)
        waitForExpectations(timeout: 5)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "FT-active-visual"; image.lifetime = .keepAlways; add(image)
        XCTAssertTrue(state.label.contains("sceneViews=1") && state.label.contains("drawnViews=1"), state.label)
        app.buttons["IndicatorStartB"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS %@", "active=2"), evaluatedWith: state); waitForExpectations(timeout: 5)
        app.buttons["IndicatorStopA"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS %@", "active=1"), evaluatedWith: state); waitForExpectations(timeout: 5)
        XCTAssertTrue(state.label.contains("sceneViews=1") && state.label.contains("drawnViews=1"), state.label)
        app.buttons["IndicatorStopB"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS %@", "active=0"), evaluatedWith: state); waitForExpectations(timeout: 5)
        expectation(for: NSPredicate(format: "label CONTAINS %@", "sceneViews=0"), evaluatedWith: state); waitForExpectations(timeout: 5)
        app.buttons["IndicatorStartA"].tap()
        expectation(for: NSPredicate(format: "label CONTAINS %@", "active=1"), evaluatedWith: state); waitForExpectations(timeout: 5)
        app.buttons["IndicatorPush"].tap()
        XCTAssertTrue(app.navigationBars["Dark fixture"].waitForExistence(timeout: 5))
        let dark = XCTAttachment(screenshot: app.screenshot()); dark.name = "FT-dark-navigation"; dark.lifetime = .keepAlways; add(dark)
        app.navigationBars["Dark fixture"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTAttachment(screenshot: app.screenshot()); rotated.name = "FT-landscape"; rotated.lifetime = .keepAlways; add(rotated)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(state.label.contains("drawnViews=1"), state.label)

    }
}

extension IrodoriVoiceRegistrationUITests {
    func testLegacyHiddenVoiceRequiresConfirmationAndIsNotAutomaticallyPurged() {
        let app = launch(legacyHidden: true)
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        let legacy = app.staticTexts["以前に一覧から外した声"]
        reveal(legacy, in: app); XCTAssertTrue(legacy.exists)
        let purge = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriPurgeLegacy-")).firstMatch
        reveal(purge, in: app); purge.tap()
        XCTAssertTrue(app.alerts["声を完全に削除しますか？"].waitForExistence(timeout: 5))
        app.alerts.buttons["キャンセル"].tap(); XCTAssertTrue(purge.exists)
        purge.tap(); app.alerts.buttons["完全に削除"].tap()
        XCTAssertTrue(app.staticTexts["声ファイルと元音声を削除しました。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriPurgeLegacy-")).firstMatch.exists)
        screenshot("legacy-hidden-voice-deleted")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testPermanentVoiceDeleteEnglishConfirmationKeepsVoiceOnCancel() {
        let app = launch(english: true)
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        let row = registeredVoiceRow("登録済みの声B", in: app)
        let remove = row.buttons["Delete"]; reveal(remove, in: app); remove.tap()
        let alert = app.alerts["Permanently delete this voice?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "This cannot be undone")).firstMatch.exists)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "voice-delete-confirm-en"; image.lifetime = .keepAlways; add(image)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testSingleVoiceExportOptionsCompactListAndShareCanCancel() { checkVoiceExport(english: false, largeText: false) }
    func testSingleVoiceExportEnglishLargeTextCanCancel() { checkVoiceExport(english: true, largeText: true) }
    private func checkVoiceExport(english: Bool, largeText: Bool) {
        let app = launch(english: english, largeText: largeText, exportVoice: true)
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.navigationBars["登録済みの声"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["利用可能"].exists)
        XCTAssertFalse(app.staticTexts["使用中のため削除できません。発話設定で別の声を選ぶと削除できます。"].exists)
        let missing = app.staticTexts["声ファイル未取得：対応するファイルを取り込んでください"]; reveal(missing, in: app); XCTAssertTrue(missing.exists)
        let row = registeredVoiceRow("登録済みの声B", in: app)
        let details = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriDetails-")).firstMatch
        reveal(details, in: app, upward: false); details.tap()
        let share = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriShare-")).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5)); let identifier = share.identifier; share.tap()
        let original = app.switches["IrodoriShareOriginal"]
        reveal(original, in: app)
        XCTAssertTrue(original.waitForExistence(timeout: 5)); XCTAssertEqual(original.value as? String, "0"); XCTAssertTrue(original.isEnabled)
        original.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        screenshot("single-voice-export-switch-after-tap")
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: original); waitForExpectations(timeout: 3)
        let prepare = app.buttons["IrodoriSharePrepare"]; reveal(prepare, in: app)
        screenshot("single-voice-export-original-choice-and-warning")
        app.buttons[english ? "Cancel" : "キャンセル"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5)); details.tap(); XCTAssertTrue(share.waitForExistence(timeout: 5)); share.tap()
        reveal(original, in: app)
        XCTAssertTrue(original.waitForExistence(timeout: 5)); XCTAssertEqual(original.value as? String, "0")
        original.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: original); waitForExpectations(timeout: 3)
        reveal(prepare, in: app); prepare.tap()
        XCTAssertTrue(identifier.hasPrefix("IrodoriShare-"))
        let contexts = [app, XCUIApplication(bundleIdentifier: "com.apple.SharingUIService"), XCUIApplication(bundleIdentifier: "com.apple.springboard")]
        let filename = NSPredicate(format: "label CONTAINS %@", "IrodoriVoice-")
        var sharing: XCUIApplication?
        let appeared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            for context in contexts where context.descendants(matching: .any).matching(filename).firstMatch.exists { sharing = context; return true }
            return false
        }, object: nil)
        let ready = XCTWaiter.wait(for: [appeared], timeout: 10) == .completed
        if !ready { screenshot("system-share-hierarchy-failure"); for context in contexts { print("SHARE_CONTEXT " + context.debugDescription) } }
        XCTAssertTrue(ready)
        guard let sharing else { return }
        let file = sharing.descendants(matching: .any).matching(filename).firstMatch
        screenshot("single-voice-system-share-sheet")
        // Stable system identifier; index-based matches change while the service loads.
        let close = sharing.descendants(matching: .any).matching(identifier: "header.closeButton").firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5)); close.tap()
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        XCTAssertTrue(details.waitForExistence(timeout: 5)); XCTAssertTrue(details.isHittable)
    }
    func testGenerationSeedStepperKeepsDirectEntry() {
        let app = launch(); open(app)
        let seed = app.textFields["IrodoriGenerationSeed"]
        let seedStepper = app.steppers["IrodoriSeedStepper"]
        let minus = seedStepper.buttons.element(boundBy: 0)
        let plus = seedStepper.buttons.element(boundBy: 1)
        reveal(seed, in: app)
        screenshot("generation-seed-and-steps")
        XCTAssertTrue(minus.isHittable && plus.isHittable)
        XCTAssertLessThan(seed.frame.maxX, minus.frame.midX)
        plus.tap()
        XCTAssertEqual(seed.value as? String, "2")
        minus.tap()
        XCTAssertEqual(seed.value as? String, "1")
        seed.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        seed.typeText(XCUIKeyboardKey.delete.rawValue + "7")
        XCTAssertEqual(seed.value as? String, "7")
    }

    func testRepeatedGenerationDoesNotJumpAwayFromGenerationControls() {
        let app = launch(); open(app)
        let generate = app.buttons["IrodoriGenerateVoice"]
        reveal(generate, in: app); XCTAssertEqual(generate.label, "生成して試聴する"); generate.tap()
        reveal(app.buttons["IrodoriAuditionCandidate"], in: app); XCTAssertTrue(app.buttons["IrodoriAuditionCandidate"].waitForExistence(timeout: 10))
        let seed = app.textFields["IrodoriGenerationSeed"]
        reveal(seed, in: app, upward: false); app.steppers["IrodoriSeedStepper"].buttons.element(boundBy: 1).tap()
        reveal(generate, in: app)
        let oldY = generate.frame.midY
        generate.tap()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: generate); waitForExpectations(timeout: 10)
        XCTAssertTrue(generate.isHittable)
        XCTAssertEqual(generate.frame.midY, oldY, accuracy: 3)
        screenshot("repeat-generation-keeps-input-position")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testActivityIndicatorPadUsesSceneOverlay() {
        let app = XCUIApplication(); app.launchArguments = ["-ActivityIndicatorVisualUITesting"]; app.launch()
        app.buttons["IndicatorStartA"].tap()
        let state = app.staticTexts["IndicatorVisualState"]
        expectation(for: NSPredicate(format: "label CONTAINS %@", "active=1"), evaluatedWith: state); waitForExpectations(timeout: 5)
        expectation(for: NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "sceneViews=1", "drawnViews=1"), evaluatedWith: state); waitForExpectations(timeout: 5)
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "indicator-ipad-scene-overlay"; image.lifetime = .keepAlways; add(image)
        app.buttons["IndicatorStopA"].tap()
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testSharedVoiceOSURLDeliveryAndDocumentPickerShowResults() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VOICE_IMPORT_FILES_FIXTURE"] == "1", "Host-seeded isolated local Files ZIP fixture required; see voice-import-route-report.txt")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriVoiceURLTesting", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        app.buttons["OpenValidVoiceZIP"].tap()
        XCTAssertTrue(app.staticTexts["声を取り込みました"].firstMatch.waitForExistence(timeout: 15))
        screenshot("voice-zip-os-scene-import-success"); app.buttons["OK"].tap()
        app.buttons["OpenInvalidVoiceZIP"].tap()
        XCTAssertTrue(app.staticTexts["声を取り込めませんでした"].firstMatch.waitForExistence(timeout: 10))
        screenshot("voice-zip-os-scene-import-error"); app.buttons["OK"].tap()
        app.buttons["ChooseVoiceZIP"].tap()
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "IrodoriVoice-OS取込用の声-")).firstMatch
        XCTAssertTrue(app.collectionViews["File View"].waitForExistence(timeout: 5), app.debugDescription)
        if !file.waitForExistence(timeout: 2) {
            let folder = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "VoiceImportFixture")).firstMatch
            XCTAssertTrue(folder.waitForExistence(timeout: 5), app.debugDescription); folder.tap()
        }
        XCTAssertTrue(file.waitForExistence(timeout: 10), app.debugDescription)
        screenshot("voice-zip-system-document-picker"); file.tap()
        // Some document provider versions require an explicit Open after selection.
        if app.buttons["開く"].waitForExistence(timeout: 2) { app.buttons["開く"].tap() }
        XCTAssertTrue(app.staticTexts["声を取り込みました"].firstMatch.waitForExistence(timeout: 15))
        screenshot("voice-zip-document-picker-import-success"); app.buttons["OK"].tap()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "IrodoriSelect-", "OS取込用の声")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["IrodoriLibraryCurrentVoice"].label.contains("登録済みの声A"))
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testFilesOpenInSharedVoiceShowsImportResult() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VOICE_IMPORT_FILES_FIXTURE"] == "1", "Host-seeded isolated local Files ZIP fixture required; see voice-import-route-report.txt")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriVoiceURLTesting", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp"); files.terminate(); files.activate()
        let browse = files.tabBars.buttons["ブラウズ"]
        XCTAssertTrue(browse.waitForExistence(timeout: 5)); browse.tap()
        let zip = files.descendants(matching: .any).matching(NSPredicate(format:"label BEGINSWITH %@", "IrodoriVoice-OS取込用の声-")).firstMatch
        let folder = files.cells.matching(NSPredicate(format:"label BEGINSWITH %@", "VoiceImportFixture")).firstMatch
        if !zip.waitForExistence(timeout: 2) {
            if !folder.exists {
                let local = files.descendants(matching: .any).matching(NSPredicate(format:"label == %@", "このiPhone内")).firstMatch
                XCTAssertTrue(local.waitForExistence(timeout: 5), files.debugDescription); local.tap()
            }
            XCTAssertTrue(folder.waitForExistence(timeout: 5), files.debugDescription); folder.tap()
        }
        XCTAssertTrue(zip.waitForExistence(timeout: 5), files.debugDescription); zip.press(forDuration: 1)
        let share = files.collectionViews.cells.buttons["共有"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5)); share.tap()
        let contexts = [files, XCUIApplication(bundleIdentifier: "com.apple.SharingUIService"), XCUIApplication(bundleIdentifier: "com.apple.springboard")]
        var target: XCUIElement?
        let appears = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            for context in contexts {
                let item = context.cells.matching(NSPredicate(format:"identifier == 'shareCell' AND label == %@", "ことせかい")).firstMatch
                if item.exists && item.frame.minY > 100 { target = item; return true }
            }
            return false
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for:[appears],timeout: 5), .completed, contexts.map(\.debugDescription).joined(separator:"\n"))
        let before = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); before.name = "files-native-open-in-target"; before.lifetime = .keepAlways; add(before)
        print("OPENIN_TARGET " + (target?.label ?? "missing"))
        target?.tap()
        let after = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); after.name = "files-native-open-in-after-tap"; after.lifetime = .keepAlways; add(after)
        XCTAssertTrue(app.staticTexts["声を取り込みました"].firstMatch.waitForExistence(timeout: 15), app.debugDescription + "\nFILES_AFTER_OPENIN\n" + files.debugDescription)
        screenshot("voice-zip-files-native-open-in-success"); app.buttons["OK"].tap()
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testLibraryPreviewFailureShowsAcknowledgmentWithoutScrolling() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriLibraryPreviewFailureTesting", "-AppleLanguages", "(ja)"]
        app.launch()
        let entry = app.cells["IrodoriVoiceEntry"]
        reveal(entry, in: app); entry.tap()
        let preview = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriAudition-")).firstMatch
        reveal(preview, in: app); preview.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.staticTexts["声の操作を完了できませんでした"].exists)
        alert.buttons["OK"].tap()
        XCTAssertFalse(alert.exists)
        XCTAssertTrue(preview.exists)
    }

    func testCreatorRetainsGenerationInputsButNotCandidateAcrossBackAndSwitch() {
        let app=launch();open(app)
        XCTAssertFalse(app.buttons["IrodoriImportVoice"].exists)
        let caption=app.descendants(matching:.any).matching(identifier:"IrodoriGenerationCaption").firstMatch
        let sample=app.descendants(matching:.any).matching(identifier:"IrodoriSampleText").firstMatch
        reveal(caption,in:app);caption.tap();caption.typeText("保持する説明")
        app.buttons["IrodoriDismissKeyboard"].tap()
        reveal(sample,in:app);sample.tap();sample.typeText("保持する試聴文")
        app.buttons["IrodoriDismissKeyboard"].tap()
        let savedCaption=caption.value as? String, savedSample=sample.value as? String
        XCTAssertTrue(savedCaption?.contains("保持する説明") == true)
        XCTAssertTrue(savedSample?.contains("保持する試聴文") == true)
        let seed=app.textFields["IrodoriGenerationSeed"]
        reveal(seed,in:app)
        app.buttons["IrodoriSeedStepper-Increment"].tap()
        XCTAssertEqual(seed.value as? String,"2")
        let steps=app.steppers["IrodoriStepsStepper"]
        let increment=app.buttons["IrodoriStepsStepper-Increment"]
        reveal(increment,in:app);increment.tap()
        XCTAssertEqual(steps.value as? String,"5")
        let generate=app.buttons["IrodoriGenerateVoice"];reveal(generate,in:app);generate.tap()
        screenshot("creator-after-generation-before-scroll"); let name=app.textFields["IrodoriVoiceName"];reveal(name,in:app);XCTAssertTrue(name.waitForExistence(timeout:10))
        replace(name,text:"保持する候補");app.buttons["IrodoriDismissKeyboard"].tap()
        screenshot("creator-description-full-screen-candidate")
        creatorBack(app, title: "説明から声を作る")
        let file=app.buttons["IrodoriStartFileImport"];XCTAssertTrue(file.waitForExistence(timeout:5));file.tap()
        XCTAssertTrue(app.navigationBars["ファイルから声を取り込む"].waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["IrodoriGenerateVoice"].exists);XCTAssertFalse(app.buttons["IrodoriAdoptVoice"].exists)
        XCTAssertTrue(app.buttons["IrodoriImportVoice"].exists)
        screenshot("creator-file-full-screen-independent-draft")
        creatorBack(app, title: "ファイルから声を取り込む")
        app.buttons["IrodoriStartGeneration"].tap()
        reveal(caption,in:app);XCTAssertEqual(caption.value as? String,savedCaption)
        reveal(sample,in:app);XCTAssertEqual(sample.value as? String,savedSample)
        reveal(seed,in:app);XCTAssertEqual(seed.value as? String,"2")
        XCTAssertEqual(steps.value as? String,"5")
        XCTAssertFalse(name.exists)
        XCTAssertFalse(app.buttons["IrodoriAuditionSource"].exists)
        screenshot("creator-inputs-retained-after-switch")
        closeCreator(app);closeLibrary(app);open(app)
        reveal(caption,in:app);XCTAssertEqual(caption.value as? String,savedCaption)
        XCTAssertFalse(app.buttons["IrodoriAdoptVoice"].exists)
        app.terminate()
        app.launch()
        open(app)
        reveal(caption,in:app);XCTAssertNotEqual(caption.value as? String,savedCaption)
        reveal(seed,in:app);XCTAssertEqual(seed.value as? String,"1")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testSceneIndicatorSurvivesTabsFullScreenAndRotation() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ActivityIndicatorVisualUITesting","-UITestingAllowRotation","-IndicatorExtendedLayoutTesting"];app.launch()
        app.buttons["IndicatorStartA"].tap();app.buttons["IndicatorShowLayout"].tap()
        let second=app.buttons["Second"].firstMatch;screenshot("indicator-tabs-presented");XCTAssertTrue(second.waitForExistence(timeout:5),app.debugDescription);second.tap()
        let state=app.staticTexts["IndicatorLayoutState"]
        expectation(for:NSPredicate(format:"label CONTAINS %@ AND label CONTAINS %@", "active=1","drawnViews=1"),evaluatedWith:state);waitForExpectations(timeout:5)
        screenshot("indicator-tabs-title-controls")
        let toggle=app.buttons["IndicatorToggleFullScreen"];toggle.tap()
        XCTAssertTrue(toggle.isHittable);XCTAssertTrue(app.buttons["IndicatorLayoutClose"].isHittable)
        XCTAssertTrue(state.label.contains("drawnViews=1"));screenshot("indicator-full-screen-safe-area")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(state.waitForExistence(timeout:5));XCTAssertTrue(state.label.contains("drawnViews=1"));screenshot("indicator-expanded-rotated")
        XCUIDevice.shared.orientation = .portrait
        toggle.tap();XCTAssertTrue(second.waitForExistence(timeout:5))
        app.buttons["IndicatorLayoutClose"].tap();app.buttons["IndicatorStopA"].tap()
        let original=app.staticTexts["IndicatorVisualState"]
        expectation(for:NSPredicate(format:"label CONTAINS %@ AND label CONTAINS %@", "active=0","drawnViews=0"),evaluatedWith:original);waitForExpectations(timeout:5)
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testFileMethodPickerCancelKeepsClipAndReturnsToMethodChooser() {
        let app = launch(media: true); open(app)
        let start = app.textFields["IrodoriClipStart"]
        reveal(start, in: app); XCTAssertTrue(start.waitForExistence(timeout: 5))
        let before = start.value as? String
        let load = app.buttons["IrodoriImportVoice"]; reveal(load, in: app, upward: false)
        XCTAssertEqual(load.label, "取り込むファイルを選択…")
        load.tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["キャンセル", "Cancel"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8)); cancel.tap()
        reveal(start, in: app); XCTAssertEqual(start.value as? String, before)
        XCTAssertFalse(app.buttons["IrodoriGenerateVoice"].exists)
        screenshot("creator-file-picker-cancel-retains-clip")
        creatorBack(app, title: "ファイルから声を取り込む")
        XCTAssertTrue(app.buttons["IrodoriStartGeneration"].waitForExistence(timeout: 5))
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testCreatorBackNavigationAccessibility() {
        let app = launch(); open(app)
        creatorBack(app, title: "説明から声を作る")
        XCTAssertTrue(app.buttons["IrodoriStartFileImport"].waitForExistence(timeout: 5))
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testColdFilesOpenInAcceptsVoiceRejectsBrokenAndAcceptsRepeat() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VOICE_IMPORT_FILES_FIXTURE"] == "1", "Host-seeded isolated local Files ZIP fixture required")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriVoiceURLTesting", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        func share(_ prefix: String, cold: Bool, success: Bool, tag: String) {
            if cold { app.terminate(); XCTAssertEqual(app.state, .notRunning) }
            let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp"); files.activate()
            let browse = files.tabBars.buttons.matching(NSPredicate(format: "label IN %@", ["ブラウズ", "Browse"])).firstMatch
            XCTAssertTrue(browse.waitForExistence(timeout: 5)); browse.tap()
            let zip = files.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            let folder = files.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "VoiceImportFixture")).firstMatch
            if !zip.waitForExistence(timeout: 2) {
                if !folder.exists {
                    let local = files.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["このiPhone内", "On My iPhone"])).firstMatch
                    XCTAssertTrue(local.waitForExistence(timeout: 5), files.debugDescription); local.tap()
                }
                XCTAssertTrue(folder.waitForExistence(timeout: 5), files.debugDescription); folder.tap()
            }
            XCTAssertTrue(zip.waitForExistence(timeout: 5)); zip.press(forDuration: 1)
            let share = files.collectionViews.cells.buttons.matching(NSPredicate(format: "label IN %@", ["共有", "Share"])).firstMatch
            XCTAssertTrue(share.waitForExistence(timeout: 5)); share.tap()
            let contexts = [files, XCUIApplication(bundleIdentifier: "com.apple.SharingUIService"), XCUIApplication(bundleIdentifier: "com.apple.springboard")]
            var target: XCUIElement?
            let appears = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                for context in contexts {
                    let item = context.cells.matching(NSPredicate(format: "identifier == 'shareCell' AND label == %@", "ことせかい")).firstMatch
                    if item.exists && item.frame.minY > 100 { target = item; return true }
                }
                return false
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [appears], timeout: 5), .completed)
            if cold { XCTAssertEqual(app.state, .notRunning) }
            target?.tap()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
            let titles = success ? ["声を取り込みました", "Voice Imported"] : ["声を取り込めませんでした", "Unable to Import Voice"]
            let result = app.staticTexts.matching(NSPredicate(format: "label IN %@", titles)).firstMatch
            let update = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "アップデートされました", "has been updated")).firstMatch
            if update.waitForExistence(timeout: 5) { screenshot(tag + "-startup-notice"); app.buttons["OK"].firstMatch.tap() }
            XCTAssertTrue(result.waitForExistence(timeout: 20), app.debugDescription)
            screenshot(tag); app.buttons["OK"].firstMatch.tap()
        }
        share("IrodoriVoice-OS取込用の声-", cold: true, success: true, tag: "cold-files-voice-import-success")
        share("IrodoriVoice-OS取込用の声-", cold: false, success: true, tag: "repeat-files-voice-import-success")
        share("IrodoriVoice-invalid", cold: true, success: false, tag: "cold-files-broken-voice-import-error")
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testAdditionalDirectCreationEntriesAndSleepSetting() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-AppleLanguages", "(ja)"]; app.launch()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.buttons["IrodoriStartGeneration"].waitForExistence(timeout: 5)); XCTAssertTrue(app.buttons["IrodoriStartFileImport"].exists); XCTAssertFalse(app.buttons["IrodoriAddVoice"].exists)
        app.buttons["IrodoriStartGeneration"].tap(); XCTAssertTrue(app.navigationBars["説明から声を作る"].waitForExistence(timeout: 5)); creatorBack(app, title: "説明から声を作る")
        app.buttons["IrodoriStartFileImport"].tap(); XCTAssertTrue(app.navigationBars["ファイルから声を取り込む"].waitForExistence(timeout: 5)); screenshot("direct-file-entry"); creatorBack(app, title: "ファイルから声を取り込む"); closeLibrary(app)
        tapOverflowAware("Ird設定", in: app)
        let sleep = app.switches["IrodoriAvoidSleep"]; reveal(sleep, in: app); XCTAssertTrue(sleep.waitForExistence(timeout: 5)); XCTAssertEqual(sleep.value as? String, "0"); print("SLEEP_SWITCH_TREE " + sleep.debugDescription)
        let inner = sleep.switches.firstMatch
        if inner.exists { inner.tap() } else { sleep.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: sleep); waitForExpectations(timeout: 5); screenshot("shared-sleep-setting")
        app.navigationBars.buttons.element(boundBy: 0).tap(); app.buttons["睡眠切替"].tap(); tapOverflowAware("Ird設定", in: app); reveal(sleep, in: app); expectation(for: NSPredicate(format: "value == %@", "0"), evaluatedWith: sleep); waitForExpectations(timeout: 5)
    }
    func testAdditionalSharedSpeakerSearchAndNovelDefault() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-AppleLanguages", "(ja)"]; app.launch()
        app.buttons["台詞割当（検証）"].tap(); tapOverflowAware("人物・声", in: app); app.cells["ManualDialogueDefaultSpeaker"].tap()
        let search = app.searchFields.firstMatch; XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("UI検証話者")
        let voice = app.cells["SharedSpeaker-UI検証話者"]; XCTAssertTrue(voice.waitForExistence(timeout: 8)); XCTAssertTrue(app.buttons["SharedSpeakerPreview-UI検証話者"].exists); screenshot("shared-speaker-search"); voice.tap()
        app.tables.staticTexts["声登録の検証人物"].tap()
        XCTAssertTrue(app.cells["SharedSpeaker-UI検証話者"].waitForExistence(timeout: 8)); app.cells["SharedSpeaker-UI検証話者"].tap()
        app.tables.staticTexts["声登録の検証人物"].tap(); XCTAssertTrue(app.staticTexts["最近選んだ話者"].waitForExistence(timeout: 5)); screenshot("shared-speaker-recents")
    }
    func testAdditionalReaderColorPreferenceSurvivesProcessRelaunch() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-ReaderAudioColorsTesting", "-ReaderAudioColorsResetFixture", "-PreGeneratedAudioSettingsTesting", UUID().uuidString, "-AppleLanguages", "(ja)"]; app.launch()
        let toggle = app.buttons["ReaderAudioColorsToggle"]; XCTAssertTrue(toggle.waitForExistence(timeout: 10)); XCTAssertEqual(toggle.value as? String, "非表示"); toggle.tap(); XCTAssertEqual(toggle.value as? String, "表示")
        app.terminate(); app.launchArguments.removeAll { $0 == "-ReaderAudioColorsResetFixture" }; app.launch(); XCTAssertTrue(toggle.waitForExistence(timeout: 10)); XCTAssertEqual(toggle.value as? String, "表示"); screenshot("reader-color-preference-restored"); toggle.tap()
        app.terminate(); app.launch(); XCTAssertTrue(toggle.waitForExistence(timeout: 10)); XCTAssertEqual(toggle.value as? String, "非表示")
    }
    func testAdditionalDuoPublicGeometryPortraitAndLandscape() {
        let app = XCUIApplication(); app.launchArguments = ["-ActivityIndicatorVisualUITesting", "-UITestingAllowRotation"]; app.launch(); app.buttons["IndicatorStartA"].tap()
        print("DUO_GEOMETRY_PORTRAIT " + app.staticTexts["IndicatorVisualState"].label); screenshot("duo-closed-portrait-after")
        XCUIDevice.shared.orientation = .landscapeLeft
        print("DUO_GEOMETRY_LANDSCAPE " + app.staticTexts["IndicatorVisualState"].label); screenshot("duo-requested-landscape-after")
        XCUIDevice.shared.orientation = .portrait; app.buttons["IndicatorStopA"].tap()
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testResumeSameChapterUsesNewlySelectedNovelSpeaker() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting",
                               "-NovelSpeakerResumeRoutingTesting", "-AppleLanguages", "(ja)"]
        app.launch()
        let probe = app.staticTexts["ResumeEngineProbe"]
        func expectEngine(_ value: String) {
            let predicate = NSPredicate(format: "label == %@", value)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: probe)], timeout: 7),
                           .completed, "Expected \(value); last dispatch: \(probe.label)")
        }
        let play = app.buttons["ResumeEnginePlay"]
        XCTAssertTrue(play.waitForExistence(timeout: 12))
        play.tap()
        expectEngine("IRODORI:IRODORI")
        app.buttons["ResumeEngineStop"].tap()
        app.buttons["ResumeEngineDetails"].tap()
        let voiceRow = app.cells["NovelDefaultSpeaker"]
        reveal(voiceRow, in: app)
        voiceRow.tap()
        let system = app.cells["SharedSpeaker-fixture-system-speaker"]
        XCTAssertTrue(system.waitForExistence(timeout: 10))
        system.tap()
        XCTAssertTrue(voiceRow.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        play.tap()
        expectEngine("AVSpeechSynthesizer:SYSTEM")
        app.buttons["ResumeEngineStop"].tap()
    }

    func testNovelDetailSpeakerLabelUpdatesWhenReturningFromPicker() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-AppleLanguages", "(ja)"]
        app.launch()

        tapOverflowAware("詳細検証", in: app)
        let row = app.cells["NovelDefaultSpeaker"]
        reveal(row, in: app)
        let title = "標準の話者：検証用のシステム音声"
        let newTitle = NSPredicate { _, _ in row.label.contains(title) || row.staticTexts[title].exists }
        XCTAssertFalse(newTitle.evaluate(with: nil), "The fixture must start with a different speaker")
        row.tap()
        let selected = app.cells["SharedSpeaker-fixture-system-speaker"]
        XCTAssertTrue(selected.waitForExistence(timeout: 10))
        selected.tap()

        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: newTitle, object: nil)], timeout: 5),
                       .completed, "The updated name must appear without reopening novel details")
        row.tap()
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        XCTAssertEqual(selected.value as? String, "選択中", "Reopening the picker must select the updated speaker")
    }

    func testAdditionalNovelDetailAndNarrationShareSameSpeakerSetting() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-AppleLanguages", "(ja)"]; app.launch()
        app.buttons["詳細検証"].tap(); let detail = app.cells["NovelDefaultSpeaker"]; reveal(detail, in: app); detail.tap()
        let standard = app.cells["SharedSpeaker-fixture-system-speaker"]; XCTAssertTrue(standard.waitForExistence(timeout: 10)); app.buttons["SharedSpeakerPreview-fixture-system-speaker"].tap(); app.buttons["SharedSpeakerPreview-fixture-system-speaker"].tap(); standard.tap()
        XCTAssertTrue(detail.waitForExistence(timeout: 5)); app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["台詞割当（検証）"].tap(); tapOverflowAware("人物・声", in: app); app.cells["ManualDialogueDefaultSpeaker"].tap()
        XCTAssertTrue(standard.waitForExistence(timeout: 10)); XCTAssertEqual(standard.value as? String, "選択中"); screenshot("novel-default-shared-with-narration")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testAdditionalSleepExplanationEnglishAccessibility() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]; app.launch()
        tapOverflowAware("Ird設定", in: app)
        let sleep = app.switches["IrodoriAvoidSleep"]; reveal(sleep, in: app)
        XCTAssertTrue(sleep.exists); XCTAssertEqual(sleep.value as? String, "0")
        screenshot("sleep-setting-English-accessibility")
        app.swipeUp(); screenshot("sleep-explanation-English-accessibility")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testRefinedLibraryJapaneseCompactDetailsAndDeleteCancel() { checkRefinedLibrary(english: false, large: false) }
    func testRefinedLibraryEnglishAccessibilityLongName() { checkRefinedLibrary(english: true, large: true) }
    #if compiler(>=6.4) && targetEnvironment(simulator)
    func testRegisteredVoiceOverSpokenOutputEnglish() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Requires the VoiceOver UI testing service in iOS 27.") }
        checkRefinedLibrary(english: true, large: true, checkVoiceOver: true)
    }

    func testRegisteredVoiceOverSpokenOutputJapanese() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Requires the VoiceOver UI testing service in iOS 27.") }
        checkRefinedLibrary(english: false, large: true, checkVoiceOver: true)
    }
    #endif
    private func checkRefinedLibrary(english: Bool, large: Bool, checkVoiceOver: Bool = false) {
        let name = large ? "Very Long Voice Name 声の名前が長い場合も読める検証用の参照音声" : "登録済みの声B"
        let app = launch(english: english, largeText: large, exportVoice: true, fixtureSecondVoiceName: name)
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app)
        // A partially visible row is hittable even behind the floating search
        // bar. Bring its center well inside the viewport before activating it.
        let safeArea = app.frame.insetBy(dx: 0, dy: app.frame.height * 0.24)
        for _ in 0..<8 {
            if entry.exists && safeArea.contains(CGPoint(x: entry.frame.midX, y: entry.frame.midY)) { break }
            let down = entry.exists && entry.frame.midY < safeArea.minY
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.42 : 0.62))
            start.press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down ? 0.62 : 0.42)))
        }
        XCTAssertTrue(entry.exists && safeArea.contains(CGPoint(x: entry.frame.midX, y: entry.frame.midY)), app.debugDescription)
        entry.tap()
        let library = app.navigationBars[english ? "Registered voices" : "登録済みの声"]
        XCTAssertTrue(library.waitForExistence(timeout: 8), app.debugDescription)
        let selected = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND value == %@", "IrodoriSelect-", english ? "Selected" : "選択中")).firstMatch
        reveal(selected, in: app); let selectedID = selected.identifier.replacingOccurrences(of: "IrodoriSelect-", with: "")
        if large {
            let search = app.searchFields["IrodoriLibrarySearch"]
            XCTAssertTrue(search.exists, app.debugDescription)
            // The UIKit search field is in a pinned SwiftUI inset. At the
            // largest size XCTest can report it as not hittable under the nav bar.
            if search.isHittable { search.tap() }
            else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)).tap() }
            app.typeText("Very Long Voice Name\n")
        }
        let expectedDetails = english ? "Details for " + name : "「" + name + "」の詳細"
        // UIKit can expose decomposed kana; assert the full label with Swift
        // string equality rather than an exact XCUI predicate.
        let details = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "IrodoriDetails-", large ? (english ? "Details for Very Long Voice Name" : "「Very Long Voice Name") : expectedDetails)).firstMatch
        // Use short scrolls entirely below the pinned search bar, including at AX XXXL.
        for _ in 0..<18 {
            if details.exists && details.isHittable { break }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.69))
                .press(forDuration: 0.08, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.52)), withVelocity: .slow, thenHoldForDuration: 0)
        }
        XCTAssertTrue(details.exists && details.isHittable, app.debugDescription)
        let detailID = details.identifier
        let voiceID = detailID.replacingOccurrences(of: "IrodoriDetails-", with: "")
        let voice = app.buttons["IrodoriSelect-" + voiceID]
        let row = registeredVoiceRow(name, in: app)
        if !large { XCTAssertTrue(row.exists); XCTAssertLessThan(row.frame.height, 70) }
        XCTAssertEqual(voice.label, name)
        XCTAssertEqual(details.label, expectedDetails)
        if large { XCTAssertLessThanOrEqual(voice.frame.maxY, details.frame.minY + 1) }
        XCTAssertTrue(app.buttons["IrodoriAudition-" + voiceID].isHittable)
        details.tap()
        let field = app.textFields["IrodoriDetailName"]
        XCTAssertTrue(field.waitForExistence(timeout: 5)); XCTAssertEqual(field.value as? String, name)
        app.buttons["IrodoriDetailCancel"].tap()
        reveal(app.buttons[detailID], in: app)
        screenshot(large ? "compact-library-English-AX" : "compact-library-Japanese")
        let edit = app.buttons["IrodoriEditVoices"]; edit.tap()
        let remove = app.buttons["IrodoriTrash-" + voiceID]
        reveal(remove, in: app); XCTAssertTrue(remove.isEnabled)
        XCTAssertEqual(remove.label, english ? "Delete " + name : "「" + name + "」を削除")
        #if compiler(>=6.4) && targetEnvironment(simulator)
        if checkVoiceOver, #available(iOS 27, *) {
            verifyRegisteredVoiceOver(name: name, delete: remove.label, preview: english ? "Preview " + name : "試聴 " + name, details: expectedDetails)
            return
        }
        #endif
        remove.tap()
        let alert = app.alerts[english ? "Permanently delete this voice?" : "声を完全に削除しますか？"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5)); alert.buttons[english ? "Cancel" : "キャンセル"].tap()
        XCTAssertTrue(voice.exists)
        if large {
            let clear = app.buttons["IrodoriLibraryClearSearch"]
            if clear.isHittable { clear.tap() }
            else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.79, dy: 0.18)).tap() }
        }
        let protected = app.buttons["IrodoriTrash-" + selectedID]
        for _ in 0..<30 {
            if protected.exists { break }
            // At AX XXXL the pinned search bar covers the old 25% drag origin.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.6)).press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.9)))
        }
        XCTAssertTrue(protected.exists); XCTAssertFalse(protected.isEnabled)
        screenshot(large ? "compact-library-edit-English-AX" : "compact-library-edit-Japanese")
    }
    #if compiler(>=6.4) && targetEnvironment(simulator)
    @available(iOS 27, *)
    private func verifyRegisteredVoiceOver(name: String, delete: String, preview: String, details: String) {
        let voiceOver = XCUIDevice.shared.voiceOverService
        let wasEnabled = voiceOver.isEnabled
        defer {
            if !wasEnabled && voiceOver.isEnabled {
                do { try voiceOver.disable() }
                catch { XCTFail("Could not restore the prior simulator VoiceOver state: \(error)") }
            }
            XCTAssertEqual(voiceOver.isEnabled, wasEnabled)
        }
        func normalized(_ text: String) -> String { text.precomposedStringWithCanonicalMapping }
        do {
            if !wasEnabled { try voiceOver.enable() }
            var spoken = [try voiceOver.currentSpeech().utterance]
            let expected = [name, delete, preview, details].map(normalized)
            for _ in 0..<30 {
                if spoken.map(normalized).contains(where: { $0.contains(expected[3]) }) { break }
                spoken.append(try voiceOver.moveForward().utterance)
            }
            let transitions = zip(spoken, spoken.dropFirst()).map { pair in
                (normalized(pair.0), normalized(pair.1))
            }
            let diagnostics = spoken.joined(separator: "\n")
            for i in 0..<(expected.count - 1) {
                XCTAssertTrue(transitions.contains {
                    $0.0.hasPrefix(expected[i]) && $0.1.contains(expected[i + 1])
                }, diagnostics)
            }
            XCTAssertTrue(normalized(try voiceOver.moveBackward().utterance).contains(expected[2]), diagnostics)
        } catch { XCTFail("Could not verify VoiceOver speech: \(error)") }
    }
    #endif

    func testRefinedNewPersonUsesCommonPickerAndNarrationIsInPeople() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-AppleLanguages", "(ja)"]; app.launch()
        app.buttons["台詞割当（検証）"].tap(); XCTAssertFalse(app.buttons["ManualDialogueDefaultSpeaker"].exists)
        tapOverflowAware("人物・声", in: app)
        let narration = app.cells["ManualDialogueDefaultSpeaker"]; XCTAssertTrue(narration.waitForExistence(timeout: 5)); narration.tap()
        XCTAssertTrue(app.searchFields["SharedSpeakerSearch"].waitForExistence(timeout: 5)); app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["ManualPeopleAdd"].tap(); let field = app.alerts.textFields["ManualDialoguePersonName"]; XCTAssertTrue(field.waitForExistence(timeout: 5)); field.typeText("新規人物の検証")
        app.alerts.buttons["保存"].tap(); app.tables.staticTexts["新規人物の検証"].tap()
        let search = app.searchFields["SharedSpeakerSearch"]; XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("UI検証話者")
        XCTAssertTrue(app.buttons["SharedSpeakerPreview-UI検証話者"].waitForExistence(timeout: 5)); app.cells["SharedSpeaker-UI検証話者"].tap()
        app.tables.staticTexts["新規人物の検証"].tap()
        XCTAssertTrue(app.staticTexts["最近選んだ話者"].waitForExistence(timeout: 5)); screenshot("new-person-common-picker-and-recents")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testClaritySingleSearchPushedExitAndSeparateGenerationVerification() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriConfirmationTextTesting", "-AppleLanguages", "(ja)"]; app.launch()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5)); XCTAssertEqual(app.searchFields.count, 1)
        XCTAssertFalse(app.buttons["閉じる"].exists)
        let search = app.searchFields.firstMatch; search.tap(); search.typeText("登録済みの声B")
        let preview = registeredVoiceRow("登録済みの声B", in: app).buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriAudition-")).firstMatch
        reveal(preview, in: app); preview.tap(); XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        search.tap(); search.typeKey("a", modifierFlags: .command); search.typeText(XCUIKeyboardKey.delete.rawValue)
        let create = app.buttons["IrodoriStartGeneration"]; reveal(create, in: app, upward: false); create.tap()
        XCTAssertTrue(app.navigationBars["説明から声を作る"].waitForExistence(timeout: 5)); XCTAssertFalse(app.staticTexts["IrodoriSelectedVoice"].exists)
        XCTAssertTrue(app.staticTexts["声の説明"].exists); XCTAssertTrue(app.staticTexts["生成に使う試聴文（1〜80文字）"].exists)
        XCTAssertTrue(app.buttons["IrodoriModelSetupLink"].exists)
        let generate = app.buttons["IrodoriGenerateVoice"]; reveal(generate, in: app); generate.tap()
        let verification = app.textFields["IrodoriConfirmationText"]; reveal(verification, in: app)
        XCTAssertEqual(verification.value as? String, "発話設定から受け取った確認文です。")
        verification.tap(); verification.typeKey("a", modifierFlags: .command); verification.typeText("確認文だけ変更。")
        app.buttons["IrodoriDismissKeyboard"].tap()
        XCTAssertTrue(app.buttons["IrodoriAuditionSource"].exists); XCTAssertTrue(app.buttons["IrodoriAuditionCandidate"].exists)
        screenshot("generation-and-verification-text-are-separate")
        closeCreator(app); closeLibrary(app)
        app.buttons["確認文（検証）"].tap()
        XCTAssertTrue(app.alerts["発話設定の確認文"].staticTexts["発話設定から受け取った確認文です。"].waitForExistence(timeout: 5))
    }
    func testClarityDetailEmptyErrorUnchangedSaveAndConfirmedDiscard() {
        let app = launch(); let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        let details = registeredVoiceRow("登録済みの声B", in: app).buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "IrodoriDetails-")).firstMatch
        reveal(details, in: app); details.tap()
        let name = app.textFields["IrodoriDetailName"]; XCTAssertTrue(name.waitForExistence(timeout: 5)); screenshot("details-top-save-and-editable-name")
        func replaceDetailName(_ text: String) {
            let count = (name.value as? String)?.count ?? 0
            // Tap beyond the short fixture name, then delete from the end.
            name.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
            if count > 0 { name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count)) }
            if !text.isEmpty { name.typeText(text); XCTAssertEqual(name.value as? String, text) }
        }
        replaceDetailName("")
        XCTAssertNotEqual(name.value as? String, "登録済みの声B")
        app.buttons["IrodoriDetailSave"].tap()
        let failure = app.alerts.firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(failure.staticTexts.allElementsBoundByIndex.contains { $0.label.contains("声の名前を入力") })
        failure.buttons["OK"].tap(); XCTAssertTrue(name.exists)
        app.buttons["IrodoriDetailCancel"].tap(); XCTAssertTrue(app.alerts["名前の変更を破棄しますか？"].waitForExistence(timeout: 5)); app.alerts.buttons["編集を続ける"].tap()
        replaceDetailName("登録済みの声B"); app.buttons["IrodoriDetailSave"].tap(); XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap(); replaceDetailName("破棄する名前"); app.buttons["IrodoriDetailCancel"].tap(); app.alerts.buttons["変更を破棄"].tap()
        XCTAssertTrue(registeredVoiceRow("登録済みの声B", in: app).exists); screenshot("detail-save-and-explicit-discard")
    }
    func testClarityPeopleNarrationNameInlinePreviewsAndNoNarrationRename() { checkClarityPeople(english: false) }
    func testClarityPeopleEnglishLongNameRightCheck() { checkClarityPeople(english: true) }
    private func checkClarityPeople(english: Bool) {
        let name = "とても長い話者名の検証用システム音声・Long Speaker Name for Preview"
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-SpeakerPickerLongNamesTesting", "-AppleLanguages", english ? "(en)" : "(ja)", "-AppleLocale", english ? "en_US" : "ja_JP"]; app.launch()
        app.buttons["台詞割当（検証）"].tap(); tapOverflowAware("人物・声", in: app)
        let narration = app.cells["ManualDialogueDefaultSpeaker"]; narration.tap()
        XCTAssertTrue(app.cells["SharedSpeaker-fixture-system-speaker"].waitForExistence(timeout: 5)); app.cells["SharedSpeaker-fixture-system-speaker"].tap()
        XCTAssertTrue(narration.staticTexts[name].waitForExistence(timeout: 5)); app.buttons["ManualNarrationPreview"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists); app.buttons["ManualNarrationPreview"].tap()
        app.tables.staticTexts["声登録の検証人物"].tap()
        let system = app.cells["SharedSpeaker-fixture-system-speaker"]; XCTAssertTrue(system.waitForExistence(timeout: 5)); system.tap()
        let personPreview = app.buttons["ManualPersonPreview-0"]; XCTAssertTrue(personPreview.waitForExistence(timeout: 5)); personPreview.tap(); XCTAssertFalse(app.alerts.firstMatch.exists); app.buttons["ManualPersonPreview-0"].tap()
        narration.tap(); XCTAssertTrue(app.searchFields["SharedSpeakerSearch"].waitForExistence(timeout: 5)); XCTAssertFalse(app.buttons["名前を編集"].exists)
        screenshot(english ? "right-checkmark-shared-picker-English-long" : "right-checkmark-shared-picker-Japanese-long")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testClarityModalLibraryKeepsCloseAndOneSearch() {
        let app = launch(); open(app)
        let generate = app.buttons["IrodoriGenerateVoice"]; reveal(generate, in: app); generate.tap()
        let register = app.buttons["IrodoriAdoptVoice"]; reveal(register, in: app); XCTAssertTrue(register.waitForExistence(timeout: 5)); register.tap()
        let browse = app.buttons["IrodoriViewRegisteredVoices"]; reveal(browse, in: app, upward: false); browse.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5)); XCTAssertEqual(app.searchFields.count, 1)
        let close = app.buttons["閉じる"]; XCTAssertTrue(close.waitForExistence(timeout: 5)); screenshot("modal-voice-library-single-search-and-close")
        close.tap(); XCTAssertTrue(app.navigationBars["説明から声を作る"].waitForExistence(timeout: 5))
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testClaritySearchOutsideTapAndScrollKeepQueryAndSelection() {
        let app = launch(); let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        let search = app.searchFields.firstMatch; XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("登録済みの声B")
        let current = app.staticTexts["IrodoriLibraryCurrentVoice"]; reveal(current, in: app); current.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5)); XCTAssertEqual(search.value as? String, "登録済みの声B")
        let back = app.navigationBars["登録済みの声"].buttons.matching(NSPredicate(format: "identifier == %@ OR label IN %@", "BackButton", ["発話設定", "Speaker settings"])).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5)); XCTAssertTrue(back.isHittable)
        search.tap(); app.cells.containing(.staticText, identifier: "IrodoriLibraryCurrentVoice").firstMatch.swipeUp(); XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "登録済みの声B"); XCTAssertEqual(current.label, "登録済みの声A")
        search.tap(); let clear = app.buttons["IrodoriLibraryClearSearch"]; XCTAssertTrue(clear.waitForExistence(timeout: 5)); clear.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5)); XCTAssertTrue(back.isHittable)
        XCTAssertTrue(registeredVoiceRow("登録済みの声A",in:app).exists); XCTAssertTrue(registeredVoiceRow("登録済みの声B",in:app).exists)
        search.tap(); search.typeText("登録済みの声B"); current.tap(); XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout:5))
        XCTAssertEqual(search.value as? String,"登録済みの声B")
        search.tap()
        let row = registeredVoiceRow("登録済みの声B",in:app)
        let info = row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriDetails-")).firstMatch
        reveal(info,in:app);info.tap();XCTAssertTrue(app.textFields["IrodoriDetailName"].waitForExistence(timeout:5));app.buttons["IrodoriDetailCancel"].tap()
        XCTAssertTrue(search.waitForExistence(timeout:5));XCTAssertEqual(search.value as? String,"登録済みの声B")
        search.tap();let preview=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriAudition-")).firstMatch
        reveal(preview,in:app);preview.tap();XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout:5));XCTAssertTrue(back.isHittable)
        screenshot("single-search-keeps-query-outside-tap-and-scroll")
        let choose=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriSelect-")).firstMatch;choose.tap()
        XCTAssertTrue(app.navigationBars["発話設定"].waitForExistence(timeout:5));XCTAssertTrue(app.cells["IrodoriVoiceEntry"].staticTexts["登録済みの声B"].exists)
    }
}

// Isolated regression for registration-only creation and explicit field controls.
extension IrodoriVoiceRegistrationUITests {
    func testRefinementFramedClearFieldsRegisterOnlyAndModalSearchExit() { checkRefinementCreation(english: false, large: false) }
    func testRefinementEnglishLargeClearFieldsAndRegistration() { checkRefinementCreation(english: true, large: true) }
    private func checkRefinementCreation(english: Bool, large: Bool) {
        let app = launch(english: english, largeText: large); open(app)
        func assertDisabled(_ button: XCUIElement) {
            app.buttons["IrodoriDismissKeyboard"].tap()
            for _ in 0..<35 {
                if button.exists, button.frame.maxY > app.frame.minY + 140, button.frame.minY < app.frame.maxY - 24 { break }
                // Use the Form margin, outside editable text, for scrolling to an offscreen disabled control.
                app.coordinate(withNormalizedOffset: CGVector(dx:0.97,dy:0.75)).press(forDuration:0.02,thenDragTo:app.coordinate(withNormalizedOffset:CGVector(dx:0.97,dy:0.4)))
            }
            XCTAssertTrue(button.exists); XCTAssertFalse(button.isEnabled)
        }
        XCTAssertFalse(app.staticTexts["IrodoriSelectedVoice"].exists)
        let caption = app.textFields["IrodoriGenerationCaption"]
        let captionClear = app.buttons["IrodoriGenerationCaptionClear"]; reveal(captionClear, in: app); captionClear.tap()
        let generate = app.buttons["IrodoriGenerateVoice"]; assertDisabled(generate)
        reveal(caption, in: app, upward: false); caption.tap(); caption.typeText("落ち着いた自然な声。説明は常に表示します。")
        let sample = app.textFields["IrodoriSampleText"]; let sampleClear = app.buttons["IrodoriSampleTextClear"]; reveal(sampleClear, in: app); sampleClear.tap()
        app.buttons["IrodoriDismissKeyboard"].tap(); assertDisabled(generate)
        reveal(sample, in: app, upward: false); sample.tap(); sample.typeText("窓のそばに読みかけの本があります。")
        app.buttons["IrodoriDismissKeyboard"].tap(); reveal(generate, in: app); XCTAssertTrue(generate.isEnabled); generate.tap()
        let verify = app.buttons["IrodoriAuditionCandidate"]; reveal(verify, in: app); XCTAssertTrue(verify.waitForExistence(timeout: 5))
        let confirmation = app.textFields["IrodoriConfirmationText"]; let clearConfirmation = app.buttons["IrodoriConfirmationTextClear"]; reveal(clearConfirmation, in: app, upward: false); clearConfirmation.tap()
        app.buttons["IrodoriDismissKeyboard"].tap(); assertDisabled(verify)
        reveal(confirmation, in: app, upward: false); confirmation.tap(); confirmation.typeText("この声で確認します。")
        app.buttons["IrodoriDismissKeyboard"].tap()
        let clearName = app.textFields["IrodoriVoiceName"].buttons.firstMatch; reveal(clearName, in: app); clearName.tap()
        app.buttons["IrodoriDismissKeyboard"].tap(); let register = app.buttons["IrodoriAdoptVoice"]; assertDisabled(register)
        let name = app.textFields["IrodoriVoiceName"]; reveal(name, in: app, upward: false); name.tap(); name.typeText("登録だけの検証声")
        app.buttons["IrodoriDismissKeyboard"].tap(); reveal(register, in: app); XCTAssertEqual(register.label, english ? "Register" : "登録")
        XCTAssertFalse(app.buttons["候補を破棄"].exists); screenshot(english ? "refinement-clear-fields-English-AX" : "refinement-framed-fields-Japanese")
        register.tap(); let library = app.buttons["IrodoriViewRegisteredVoices"]; reveal(library, in: app, upward: false); XCTAssertTrue(library.waitForExistence(timeout: 5)); library.tap()
        let current = app.staticTexts["IrodoriLibraryCurrentVoice"]; XCTAssertTrue(current.waitForExistence(timeout: 5)); XCTAssertEqual(current.label, "登録済みの声A")
        XCTAssertFalse(app.buttons["一覧を更新"].exists)
        let search = app.searchFields.firstMatch; search.tap(); search.typeText("登録だけの検証声")
        current.tap(); XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let close = app.buttons[english ? "閉じる" : "閉じる"]; XCTAssertTrue(close.waitForExistence(timeout: 5)); XCTAssertTrue(close.isHittable)
        XCTAssertEqual(search.value as? String, "登録だけの検証声")
        let registered = registeredVoiceRow("登録だけの検証声",in:app)
        for _ in 0..<20 {
            if registered.exists { break }
            app.coordinate(withNormalizedOffset:CGVector(dx:0.97,dy:0.7)).press(forDuration:0.02,thenDragTo:app.coordinate(withNormalizedOffset:CGVector(dx:0.97,dy:0.4)))
        }
        XCTAssertTrue(registered.exists)
        screenshot(english ? "refinement-modal-search-English-AX" : "refinement-modal-search-Japanese")
        close.tap(); XCTAssertTrue(app.navigationBars[english ? "Create from Description" : "説明から声を作る"].waitForExistence(timeout: 5))
    }
    func testRefinementPeopleDirectSelectionAndPencilNameEdit() {
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-AdditionalVoiceImprovementsTesting", "-SpeakerAuditionDelayedTesting", "-AppleLanguages", "(ja)"]; app.launch()
        app.buttons["台詞割当（検証）"].tap(); tapOverflowAware("人物・声", in: app)
        let person = app.tables.staticTexts["声登録の検証人物"]; XCTAssertTrue(person.waitForExistence(timeout: 5)); person.tap()
        XCTAssertTrue(app.searchFields["SharedSpeakerSearch"].waitForExistence(timeout: 5)); XCTAssertFalse(app.buttons["名前を編集"].exists)
        XCTAssertTrue(app.navigationBars.firstMatch.staticTexts.containing(NSPredicate(format:"label CONTAINS %@", "声登録の検証人物")).firstMatch.exists)
        let system = app.cells["SharedSpeaker-fixture-system-speaker"]; XCTAssertTrue(system.waitForExistence(timeout: 5)); system.tap()
        let rename = app.buttons["ManualPersonRename-0"]; XCTAssertTrue(rename.waitForExistence(timeout: 5)); XCTAssertLessThan(rename.frame.midX,app.buttons["ManualPersonPreview-0"].frame.midX); rename.tap()
        let field = app.textFields["ManualCharacterName"]; XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap(); field.typeKey("a",modifierFlags:.command); field.typeText("改名した人物")
        app.buttons["ManualCharacterSave"].tap(); XCTAssertTrue(app.tables.staticTexts["改名した人物"].waitForExistence(timeout: 5))
        app.buttons["ManualPersonPreview-0"].tap(); app.buttons["ManualPersonPreview-0"].tap(); screenshot("controls-people-pen-before-preview")
        app.cells["ManualDialogueDefaultSpeaker"].tap(); XCTAssertTrue(app.searchFields["SharedSpeakerSearch"].waitForExistence(timeout: 5)); XCTAssertFalse(app.buttons["ManualPersonRename-0"].exists)
        screenshot("refinement-person-direct-picker-and-narration")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testRefinementCreatorDocumentPickerZIPRegistersTwiceAndShowsNoRange() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VOICE_IMPORT_FILES_FIXTURE"] == "1", "Host-seeded isolated Files ZIP fixture required")
        let app = launch(media: true); open(app)
        func selectZIP(prefix: String) {
            let load = app.buttons["IrodoriImportVoice"]; reveal(load,in: app,upward: false); load.tap()
            let file = app.descendants(matching:.any).matching(NSPredicate(format:"label BEGINSWITH %@",prefix)).firstMatch
            if !file.waitForExistence(timeout: 2) {
                let browse = app.buttons.matching(NSPredicate(format:"label IN %@",["ブラウズ","Browse"])).firstMatch
                if browse.exists {browse.tap()}
                let folder = app.cells.matching(NSPredicate(format:"label BEGINSWITH %@","VoiceImportFixture")).firstMatch
                if !folder.exists {
                    let local = app.descendants(matching:.any).matching(NSPredicate(format:"label IN %@",["このiPhone内","On My iPhone"])).firstMatch
                    if local.waitForExistence(timeout: 3) {local.tap()}
                }
                if folder.waitForExistence(timeout: 5) {folder.tap()}
            }
            XCTAssertTrue(file.waitForExistence(timeout: 10),app.debugDescription); file.tap()
            let open = app.buttons.matching(NSPredicate(format:"label IN %@",["開く","Open"])).firstMatch
            if open.waitForExistence(timeout: 1) {open.tap()}
        }
        for expected in 1...2 {
            selectZIP(prefix:"IrodoriVoice-OS取込用の声-")
            let status = app.staticTexts["IrodoriVoiceStatus"]; XCTAssertTrue(status.waitForExistence(timeout: 10))
            expectation(for:NSPredicate(format:"label CONTAINS %@","完成した声を一覧に登録しました"),evaluatedWith:status);waitForExpectations(timeout:10)
            XCTAssertFalse(app.textFields["IrodoriClipStart"].exists); XCTAssertFalse(app.buttons["IrodoriAdoptVoice"].exists)
            let browse = app.buttons["IrodoriViewRegisteredVoices"]; reveal(browse,in:app,upward:false);browse.tap()
            let search=app.searchFields.firstMatch;XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("OS取込用の声")
            app.staticTexts["IrodoriLibraryCurrentVoice"].tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout:5))
            XCTAssertEqual(app.cells.containing(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriSelect-")).containing(NSPredicate(format:"label == %@","OS取込用の声")).count,expected)
            XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"登録済みの声A")
            screenshot("creator-file-picker-ZIP-count-"+String(expected));app.buttons["閉じる"].tap()
        }
        selectZIP(prefix:"IrodoriVoice-invalid")
        let failure=app.alerts["声の操作を完了できませんでした"]
        XCTAssertTrue(failure.waitForExistence(timeout:8)); XCTAssertEqual(failure.buttons.count,1)
        screenshot("creator-file-picker-invalid-ZIP-error"); failure.buttons["OK"].tap()
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testControlsDetailDeletionCancelUsedDisabledAndConfirm() {
        let app=launch();let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        let used=registeredVoiceRow("登録済みの声A",in:app)
        let info=used.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriDetails-")).firstMatch;reveal(info,in:app);info.tap()
        let delete=app.buttons["IrodoriDetailDelete"];XCTAssertTrue(delete.waitForExistence(timeout:5));XCTAssertFalse(delete.isEnabled)
        screenshot("controls-detail-used-delete-disabled");app.buttons["IrodoriDetailCancel"].tap()
        let unused=registeredVoiceRow("登録済みの声B",in:app)
        let infoB=unused.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriDetails-")).firstMatch;reveal(infoB,in:app);infoB.tap()
        XCTAssertTrue(delete.waitForExistence(timeout:5));XCTAssertTrue(delete.isEnabled);delete.tap()
        let alert=app.alerts["声を完全に削除しますか？"];XCTAssertTrue(alert.waitForExistence(timeout:5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format:"label CONTAINS %@","登録済みの声B")).firstMatch.exists)
        alert.buttons["キャンセル"].tap();XCTAssertTrue(app.textFields["IrodoriDetailName"].exists)
        app.buttons["IrodoriDetailCancel"].tap();XCTAssertTrue(unused.waitForExistence(timeout:5))
        infoB.tap();XCTAssertTrue(delete.waitForExistence(timeout:5));delete.tap();XCTAssertTrue(alert.waitForExistence(timeout:5))
        screenshot("controls-detail-delete-shared-confirmation");alert.buttons["完全に削除"].tap()
        XCTAssertTrue(app.textFields["IrodoriDetailName"].waitForNonExistence(timeout:5));XCTAssertTrue(unused.waitForNonExistence(timeout:5));XCTAssertTrue(used.exists)
    }
    func testControlsSingleLineNameAndCompactMultilineFrames() {
        let app=launch();open(app)
        let caption=app.textFields["IrodoriGenerationCaption"];reveal(caption,in:app)
        let captionHeight=caption.frame.height;XCTAssertLessThan(captionHeight,50);XCTAssertTrue(app.buttons["IrodoriGenerationCaptionClear"].exists)
        let generate=app.buttons["IrodoriGenerateVoice"];reveal(generate,in:app);generate.tap()
        let name=app.textFields["IrodoriVoiceName"];reveal(name,in:app)
        XCTAssertLessThan(name.frame.height,45);XCTAssertTrue(name.buttons.firstMatch.exists)
        print("CONTROL_INPUT_HEIGHT caption=\(captionHeight) name=\(name.frame.height)")
        name.buttons.firstMatch.tap();let cleared=name.value as? String ?? "";XCTAssertTrue(cleared.isEmpty || cleared == "声の名前") // Native .always may keep its clear control in the AX tree.
        name.tap();name.typeText("標準クリアの検証声");app.buttons["IrodoriDismissKeyboard"].tap()
        XCTAssertEqual(name.value as? String,"標準クリアの検証声");screenshot("controls-standard-name-and-compact-multiline")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testVoiceSpeakerManagementCreatesWithoutSelectingAndOpensExisting() {
        checkVoiceSpeakerManagement(english:false,large:false)
    }
    func testVoiceSpeakerManagementEnglishLargeText() {
        checkVoiceSpeakerManagement(english:true,large:true)
    }
    private func checkVoiceSpeakerManagement(english:Bool,large:Bool) {
        continueAfterFailure=false
        let app=XCUIApplication(); app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-AdditionalVoiceImprovementsTesting","-AppleLanguages",english ? "(en)":"(ja)","-AppleLocale",english ? "en_US":"ja_JP"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch();tapOverflowAware("Ird設定",in:app)
        let entry=app.buttons["IrodoriVoiceManagementEntry"];reveal(entry,in:app);entry.tap()
        XCTAssertTrue(app.searchFields["IrodoriLibrarySearch"].waitForExistence(timeout:5))
        XCTAssertFalse(app.staticTexts["IrodoriLibraryCurrentVoice"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriSelect-")).count,0)
        let row=registeredVoiceRow("登録済みの声B",in:app)
        let manage=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriManage-")).firstMatch;reveal(manage,in:app);manage.tap()
        let create=app.buttons["IrodoriCreateSpeaker"];reveal(create,in:app);create.tap()
        let name=app.textFields["IrodoriSpeakerName"];reveal(name,in:app);XCTAssertTrue(name.waitForExistence(timeout:5));XCTAssertEqual(name.value as? String,"登録済みの声B")
        app.buttons["IrodoriSpeakerCancel"].tap();XCTAssertTrue(create.waitForExistence(timeout:5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriOpenSpeaker-")).count,0)
        create.tap();reveal(name,in:app);replace(name,text:"");XCTAssertFalse(app.buttons["IrodoriSpeakerConfirm"].isEnabled)
        replace(name,text:"声Bから作成した話者");app.buttons["IrodoriSpeakerConfirm"].tap()
        reveal(app.staticTexts["IrodoriSpeakerCreated"],in:app);XCTAssertTrue(app.staticTexts["IrodoriSpeakerCreated"].waitForExistence(timeout:5))
        if large { screenshot("speaker-management-English-large-created"); app.buttons["IrodoriDetailCancel"].tap(); return }
        let linked=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriOpenSpeaker-")).firstMatch;reveal(linked,in:app,upward:false);XCTAssertTrue(linked.label.contains("声Bから作成した話者"))
        screenshot(english ? "speaker-management-English-large":"speaker-management-created")
        linked.tap();let close=app.buttons["IrodoriSpeakerSettingsClose"];XCTAssertTrue(close.waitForExistence(timeout:5));XCTAssertTrue(app.staticTexts["声Bから作成した話者"].exists);close.tap()
        reveal(create,in:app);create.tap();reveal(name,in:app);replace(name,text:"声Bから作成した話者");app.buttons["IrodoriSpeakerConfirm"].tap()
        let error=app.alerts["操作を完了できませんでした"];XCTAssertTrue(error.waitForExistence(timeout:5));error.buttons["OK"].tap()
        replace(name,text:"同じ声の別話者");app.buttons["IrodoriSpeakerConfirm"].tap()
        reveal(app.staticTexts["IrodoriSpeakerCreated"],in:app);XCTAssertTrue(app.staticTexts["IrodoriSpeakerCreated"].waitForExistence(timeout:5));XCTAssertEqual(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriOpenSpeaker-")).count,2)
        app.buttons["IrodoriDetailCancel"].tap();XCTAssertTrue(manage.waitForExistence(timeout:5))
        app.navigationBars.buttons.element(boundBy:0).tap();app.navigationBars.buttons.element(boundBy:0).tap()
        app.buttons["台詞割当（検証）"].tap();tapOverflowAware("人物・声",in:app);app.tables.staticTexts["声登録の検証人物"].tap()
        let search=app.searchFields["SharedSpeakerSearch"];XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("声Bから作成した話者")
        XCTAssertTrue(app.cells.containing(.staticText,identifier:"声Bから作成した話者").firstMatch.waitForExistence(timeout:5));screenshot("created-speaker-in-person-picker")
    }
    func testPeopleAndSharedPickerImmediatePreviewCancelFeedback() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-AdditionalVoiceImprovementsTesting","-SpeakerAuditionDelayedTesting","-AppleLanguages","(ja)"];app.launch()
        app.buttons["台詞割当（検証）"].tap();tapOverflowAware("人物・声",in:app)
        XCTAssertFalse(app.buttons["ManualPeopleStopPreview"].exists)
        let person=app.buttons["ManualPersonPreview-0"],narration=app.buttons["ManualNarrationPreview"]
        person.tap();XCTAssertTrue(person.label.contains("停止"));XCTAssertTrue(person.isEnabled);XCTAssertFalse(narration.isEnabled);screenshot("people-preview-preparing-stop")
        person.tap();XCTAssertTrue(narration.isEnabled);XCTAssertFalse(person.label.contains("停止"))
        person.tap();XCTAssertTrue(person.label.contains("停止"))
        expectation(for:NSPredicate(format:"NOT (label CONTAINS %@)","停止"),evaluatedWith:person);waitForExpectations(timeout:6)
        app.tables.staticTexts["声登録の検証人物"].tap()
        let first=app.buttons["SharedSpeakerPreview-UI検証話者"],other=app.buttons["SharedSpeakerPreview-fixture-system-speaker"]
        XCTAssertTrue(first.waitForExistence(timeout:5));XCTAssertFalse(app.buttons["SharedSpeakerStopPreview"].exists)
        first.tap();XCTAssertTrue(first.label.contains("停止"));XCTAssertFalse(other.isEnabled);screenshot("shared-picker-preparing-stop")
        first.tap();XCTAssertTrue(other.isEnabled)
        other.tap();XCTAssertTrue(other.label.contains("停止"));XCTAssertFalse(first.isEnabled)
        app.navigationBars.buttons.element(boundBy:0).tap();XCTAssertTrue(person.waitForExistence(timeout:5));XCTAssertTrue(person.isEnabled);XCTAssertFalse(person.label.contains("停止"))
        app.tables.staticTexts["声登録の検証人物"].tap();XCTAssertTrue(first.waitForExistence(timeout:5));XCTAssertTrue(first.isEnabled);XCTAssertFalse(other.label.contains("停止"))
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testBatchSelectionUsedExclusionCreateAndCancelPreserveCurrentVoice() {
        let app=launch();let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"登録済みの声A")
        app.buttons["IrodoriBatchSelect"].tap();XCTAssertFalse(app.buttons["IrodoriLibraryCurrentVoice"].exists)
        app.buttons["IrodoriBatchSelectAll"].tap();app.buttons["IrodoriBatchSpeakers"].tap()
        let count=app.staticTexts["IrodoriBatchTargetCount"];XCTAssertTrue(count.waitForExistence(timeout:5));XCTAssertTrue(count.label.hasPrefix("1"))
        XCTAssertTrue(app.staticTexts["既にこの声を使っている発話設定"].exists)
        screenshot("batch-used-voices-initially-excluded")
        let confirm=app.buttons["IrodoriBatchConfirm"];reveal(confirm,in:app);confirm.tap()
        let result=app.staticTexts.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriBatchResult-")).firstMatch
        for _ in 0..<6 { if result.exists { break }; app.swipeUp() };XCTAssertTrue(result.waitForExistence(timeout:8));screenshot("batch-speaker-created-result")
        app.buttons["IrodoriBatchClose"].tap();app.buttons["IrodoriBatchSelect"].tap()
        XCTAssertTrue(app.staticTexts["IrodoriLibraryCurrentVoice"].waitForExistence(timeout:5));XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"登録済みの声A")
        app.buttons["IrodoriBatchSelect"].tap();app.buttons["IrodoriBatchSelectAll"].tap();app.buttons["IrodoriBatchSpeakers"].tap()
        XCTAssertTrue(count.waitForExistence(timeout:5));XCTAssertTrue(count.label.hasPrefix("0"));app.buttons["IrodoriBatchClose"].tap();app.buttons["IrodoriBatchSelect"].tap()
    }
    func testBatchExportConditionsSearchSelectionAndShareCancel() {
        let app=launch(exportVoice:true);let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        let search=app.searchFields["IrodoriLibrarySearch"];search.tap();search.typeText("登録済みの声B")
        app.buttons["IrodoriBatchSelect"].tap();app.buttons["IrodoriBatchSelectAll"].tap();app.buttons["IrodoriBatchExport"].tap()
        let count=app.staticTexts["IrodoriBatchTargetCount"];XCTAssertTrue(count.waitForExistence(timeout:5));XCTAssertTrue(count.label.hasPrefix("1"))
        let original=app.switches["IrodoriBatchOriginals"];XCTAssertTrue(original.exists);XCTAssertEqual(original.value as? String,"1")
        let confirm=app.buttons["IrodoriBatchConfirm"];reveal(confirm,in:app)
        let unknown=app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","記録なし（要確認）")).firstMatch
        for _ in 0..<5 { if unknown.exists { break }; app.swipeUp() };XCTAssertTrue(unknown.exists)
        screenshot("batch-per-voice-conditions-and-original-confirmation")
        app.buttons["IrodoriBatchClose"].tap();app.buttons["IrodoriBatchExport"].tap();reveal(confirm,in:app)
        expectation(for:NSPredicate(format:"enabled == true"),evaluatedWith:confirm);waitForExpectations(timeout:5);confirm.tap()
        let contexts=[app,XCUIApplication(bundleIdentifier:"com.apple.SharingUIService"),XCUIApplication(bundleIdentifier:"com.apple.springboard")]
        var sharing:XCUIApplication?
        let shown=XCTNSPredicateExpectation(predicate:NSPredicate {_,_ in
            for context in contexts where context.descendants(matching:.any).matching(NSPredicate(format:"label CONTAINS %@","IrodoriVoices-")).firstMatch.exists {sharing=context;return true};return false
        },object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[shown],timeout:15),.completed)
        guard let sharing else {return};screenshot("batch-system-share-sheet")
        let close=sharing.descendants(matching:.any).matching(identifier:"header.closeButton").firstMatch;XCTAssertTrue(close.waitForExistence(timeout:5));close.tap()
        XCTAssertTrue(app.buttons["IrodoriBatchSelect"].waitForExistence(timeout:5));app.buttons["IrodoriBatchSelect"].tap()
        XCTAssertEqual(search.value as? String,"登録済みの声B");XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"登録済みの声A")
    }
    func testBatch66SelectionEnglishLargeTextNoImplicitAction() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-IrodoriBatch66Testing","-AppleLanguages","(en)","-AppleLocale","en_US","-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"];app.launch()
        let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        reveal(app.staticTexts["IrodoriLibraryCurrentVoice"],in:app);XCTAssertTrue(app.staticTexts["IrodoriLibraryCurrentVoice"].waitForExistence(timeout:5));app.buttons["IrodoriBatchSelect"].tap();app.buttons["IrodoriBatchSelectAll"].tap()
        screenshot("batch-66-English-accessibility-selection");if app.buttons["IrodoriBatchActions"].exists {app.buttons["IrodoriBatchActions"].tap()};app.buttons["IrodoriBatchSpeakers"].tap();let count=app.staticTexts["IrodoriBatchTargetCount"];XCTAssertTrue(count.waitForExistence(timeout:5));XCTAssertTrue(count.label.hasPrefix("65"));screenshot("batch-66-English-accessibility-confirmation")
        app.buttons["IrodoriBatchClose"].tap();app.buttons["IrodoriBatchSelect"].tap();reveal(app.staticTexts["IrodoriLibraryCurrentVoice"],in:app);XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"Batch Voice 00")
    }
    func testDedicatedVoiceArchiveOSReceiverReportsValidAndInvalidWithoutAdopting() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriVoiceURLTesting", "-AppleLanguages", "(ja)"]
        app.launch()
        app.buttons["OpenValidVoiceZIP"].tap()
        XCTAssertTrue(app.staticTexts["声を取り込みました"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["OK"].tap()
        app.buttons["OpenInvalidVoiceZIP"].tap()
        XCTAssertTrue(app.staticTexts["声を取り込めませんでした"].firstMatch.waitForExistence(timeout: 10))
        screenshot("dedicated-voice-archive-invalid-error"); app.buttons["OK"].tap()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry, in: app); entry.tap()
        XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label, "登録済みの声A")
    }

    func testBatchZIPOSReceiverImportsAllAndReportsCount() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-IrodoriBatchURLTesting","-AppleLanguages","(ja)"];app.launch()
        tapOverflowAware("ZIPを開く",in:app);XCTAssertTrue(app.staticTexts["声を取り込みました"].waitForExistence(timeout:15))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH %@","3件の声を取り込みました")).firstMatch.exists);screenshot("batch-os-handoff-count-3");app.buttons["OK"].tap()
        let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap();let search=app.searchFields["IrodoriLibrarySearch"];search.tap();search.typeText("OS取込用の声");app.staticTexts["IrodoriLibraryCurrentVoice"].tap()
        XCTAssertEqual(app.cells.containing(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriSelect-")).count,3);XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"登録済みの声A")
    }
}

extension IrodoriVoiceRegistrationUITests {
    func testBatchZIPDocumentPickerThenCreatorFilePickerRepeatAndInvalid() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-IrodoriBatchURLTesting","-AppleLanguages","(ja)"];app.launch()
        func pick(_ prefix:String) {
            let file=app.descendants(matching:.any).matching(NSPredicate(format:"label BEGINSWITH %@",prefix)).firstMatch
            if !file.waitForExistence(timeout:2) {
                let browse=app.buttons.matching(NSPredicate(format:"label IN %@",["ブラウズ","Browse"])).firstMatch;if browse.exists {browse.tap()}
                let folder=app.cells.matching(NSPredicate(format:"label BEGINSWITH %@","VoiceBatchFixtureTask2")).firstMatch
                let local=app.cells.matching(NSPredicate(format:"identifier == %@ OR label IN %@","DOC.sidebar.item.このiPhone内",["このiPhone内","On My iPhone"])).firstMatch
                if local.waitForExistence(timeout:2) {local.tap()}
                XCTAssertTrue(folder.waitForExistence(timeout:5),app.debugDescription);folder.tap()
            }
            XCTAssertTrue(file.waitForExistence(timeout:10),app.debugDescription);file.tap()
            let open=app.buttons.matching(NSPredicate(format:"label IN %@",["開く","Open"])).firstMatch;if open.waitForExistence(timeout:1){open.tap()}
        }
        tapOverflowAware("書類選択",in:app);pick("IrodoriVoices-")
        XCTAssertTrue(app.staticTexts["声を取り込みました"].waitForExistence(timeout:15));app.buttons["OK"].tap()
        tapOverflowAware("取込件数",in:app);XCTAssertTrue(app.alerts.staticTexts["voices=3 current=登録済みの声A"].waitForExistence(timeout:5));app.buttons["OK"].tap()
        let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap();app.buttons["IrodoriStartFileImport"].tap()
        let load=app.buttons["IrodoriImportVoice"];reveal(load,in:app);load.tap();pick("IrodoriVoices-")
        let status=app.staticTexts["IrodoriVoiceStatus"];XCTAssertTrue(status.waitForExistence(timeout:10))
        expectation(for:NSPredicate(format:"label BEGINSWITH %@","3件の声を取り込みました"),evaluatedWith:status);waitForExpectations(timeout:10)
        XCTAssertFalse(app.textFields["IrodoriClipStart"].exists);screenshot("batch-file-picker-prepared-voices-no-range-editor")
        creatorBack(app,title:"ファイルから声を取り込む");closeLibrary(app)
        tapOverflowAware("取込件数",in:app);XCTAssertTrue(app.alerts.staticTexts["voices=6 current=登録済みの声A"].waitForExistence(timeout:5));app.buttons["OK"].tap()
        tapOverflowAware("書類選択",in:app);pick("IrodoriVoice-invalid")
        XCTAssertTrue(app.staticTexts["声を取り込めませんでした"].waitForExistence(timeout:10));screenshot("batch-file-picker-invalid-explicit-error");app.buttons["OK"].tap()
        tapOverflowAware("取込件数",in:app);XCTAssertTrue(app.alerts.staticTexts["voices=6 current=登録済みの声A"].waitForExistence(timeout:5))
    }
}


extension IrodoriVoiceRegistrationUITests {
    private func revealDuplicate(_ element: XCUIElement, in app: XCUIApplication, upward: Bool = true) {
        for _ in 0..<20 {
            if element.exists && element.isHittable { return }
            // The iPad sheet is narrower than the application window. Scroll
            // its own collection view, not an application coordinate outside it.
            let count = app.collectionViews.count
            let content = count > 0 ? app.collectionViews.element(boundBy:count-1) : app
            let start = content.coordinate(withNormalizedOffset:CGVector(dx:0.65,dy:upward ? 0.70 : 0.30))
            let end = content.coordinate(withNormalizedOffset:CGVector(dx:0.65,dy:upward ? 0.30 : 0.70))
            start.press(forDuration:0.02,thenDragTo:end)
        }
        screenshot("duplicate-scroll-failure")
        XCTAssertTrue(element.exists && element.isHittable)
    }
    func testDuplicateScanKeeperUsedProtectionCancelAndDelete() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriDuplicateTesting", "-AppleLanguages", "(ja)"]; app.launch()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry,in:app); entry.tap()
        let find = app.buttons["IrodoriFindDuplicates"]; reveal(find,in:app); find.tap()
        let scan = app.buttons["IrodoriDuplicateScan"]; XCTAssertTrue(scan.waitForExistence(timeout:5)); scan.tap()
        let keepA = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@ AND label == %@", "IrodoriDuplicateKeep-", "登録済みの声A")).firstMatch
        let keepB = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@ AND label == %@", "IrodoriDuplicateKeep-", "登録済みの声B")).firstMatch
        revealDuplicate(keepA,in:app); keepA.tap()
        let idA = String(keepA.identifier.dropFirst("IrodoriDuplicateKeep-".count))
        let deleteA = app.buttons["IrodoriDuplicateDelete-"+idA]; revealDuplicate(deleteA,in:app); XCTAssertFalse(deleteA.isEnabled)
        revealDuplicate(keepB,in:app); let idB = String(keepB.identifier.dropFirst("IrodoriDuplicateKeep-".count))
        let deleteB = app.buttons["IrodoriDuplicateDelete-"+idB]
        revealDuplicate(deleteB,in:app); XCTAssertTrue(deleteB.isEnabled)
        screenshot("duplicate-keeper-used-protection-and-metadata")
        deleteB.tap(); XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:5)); app.alerts.buttons["キャンセル"].tap()
        XCTAssertTrue(keepB.exists); XCTAssertFalse(keepB.isSelected); XCTAssertTrue(deleteB.isEnabled); deleteB.tap(); XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:5)); app.alerts.buttons["完全に削除"].tap()
        XCTAssertFalse(app.staticTexts["IrodoriDuplicateNone"].exists) // rescan is explicit after a deletion.
        revealDuplicate(scan,in:app,upward:false); scan.tap(); let none=app.staticTexts["IrodoriDuplicateNone"]; revealDuplicate(none,in:app); XCTAssertTrue(none.exists)
        app.buttons["IrodoriDuplicateClose"].tap()
        let current = app.staticTexts["IrodoriLibraryCurrentVoice"]; reveal(current,in:app); XCTAssertEqual(current.label,"登録済みの声A")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format:"identifier == %@", "IrodoriSelect-"+idB)).firstMatch.exists)
    }
    func testDuplicateScanEnglishLargeTextNoImplicitDeletion() {
        continueAfterFailure = false
        let app = XCUIApplication(); app.launchArguments = ["-IrodoriVoiceRegistrationUITesting", "-IrodoriDuplicateTesting", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]; app.launch()
        let entry = app.cells["IrodoriVoiceEntry"]; reveal(entry,in:app); entry.tap(); let find = app.buttons["IrodoriFindDuplicates"]; reveal(find,in:app); find.tap()
        let scan = app.buttons["IrodoriDuplicateScan"]; revealDuplicate(scan,in:app); scan.tap()
        let keeper = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "IrodoriDuplicateKeep-")).firstMatch
        revealDuplicate(keeper,in:app); screenshot("duplicate-English-accessibility-metadata")
        for button in app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "IrodoriDuplicateDelete-")).allElementsBoundByIndex { XCTAssertFalse(button.isEnabled) }
        app.buttons["IrodoriDuplicateClose"].tap(); XCTAssertTrue(app.buttons["IrodoriBatchSelect"].waitForExistence(timeout:5))
    }
}

final class IrodoriRemoteCatalogUITests: XCTestCase {
    private let firstID="45b1f747-84b5-4f11-b315-7f62bfeb5610"
    private func shot(_ name:String) {let a=XCTAttachment(screenshot:XCUIScreen.main.screenshot());a.name=name;a.lifetime = .keepAlways;add(a)}
    private func open(settings:Bool,missing:Bool=false,largeText:Bool=false,accessibilityFixture:Bool=false,batch59:Bool=false)->XCUIApplication {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP","-IrodoriDevelopmentCatalogURL","http://172.21.139.109:8877/catalog.json"]
        if missing {app.launchArguments.append("-IrodoriCatalogMissingUITesting")}
        if accessibilityFixture || batch59 {app.launchArguments.append("-IrodoriCatalogAccessibilityTesting")}
        if batch59 {app.launchArguments.append("-IrodoriCatalogBatch59Testing")}
        if largeText {app.launchArguments += ["-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"]}
        if settings {app.launchArguments.append("-IrodoriDirectSettingsTesting")}
        app.launch()
        if settings {
            let link=app.buttons["IrodoriVoiceManagementEntry"]
            for _ in 0..<14 {if link.exists && link.isHittable{break};app.swipeUp()}
            XCTAssertTrue(link.waitForExistence(timeout:5));link.tap()
        }
        else {let summary=app.cells["SpeakerSummary-UI検証話者"];if summary.waitForExistence(timeout:10) {summary.tap()};let link=app.cells["IrodoriVoiceEntry"];for _ in 0..<12 {if link.exists && link.isHittable {break};app.swipeUp()};XCTAssertTrue(link.exists);link.tap()}
        let entry=app.buttons["IrodoriCatalogEntry"];XCTAssertTrue(entry.waitForExistence(timeout:8))
        let generation=app.buttons["IrodoriStartGeneration"];let file=app.buttons["IrodoriStartFileImport"]
        if largeText {
            // At the largest accessibility size a lazy List may not yet have
            // realized the lower rows. Check reachability, not simultaneous frames.
            for item in [generation, file] {
                for _ in 0..<10 {if item.isHittable {break};app.swipeUp()}
                XCTAssertTrue(item.isHittable)
            }
            for _ in 0..<10 {if entry.isHittable {break};app.swipeDown()}
            XCTAssertTrue(entry.isHittable)
        } else {
            XCTAssertLessThan(entry.frame.minY,generation.frame.minY);XCTAssertLessThan(generation.frame.minY,file.frame.minY)
        }
        shot(settings ? "catalog-entry-management-blue-first":"catalog-entry-selection-blue-first")
        entry.tap()
        XCTAssertTrue(app.staticTexts["IrodoriCatalogCount"].waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(app.staticTexts["IrodoriCatalogCount"].label.contains(batch59 ? "59" : accessibilityFixture ? "3" : (missing ? "1":"56")));return app
    }
    func testLAN56FromManagementPreviewImportDuplicateCancelAndDetails() {
        let app=open(settings:true)
        shot("catalog-56-management")
        print("CATALOG HIERARCHY "+app.debugDescription);let preview=app.buttons["IrodoriCatalogPreview-"+firstID];for _ in 0..<3 {if preview.exists && preview.isHittable {break};app.swipeUp()};XCTAssertTrue(preview.exists,app.debugDescription);preview.tap()
        XCTAssertTrue(preview.label.contains("停止"));Thread.sleep(forTimeInterval:0.7);shot("catalog-wav-preview");if preview.label.contains("停止") {preview.tap()}
        let button=app.buttons["IrodoriCatalogImport-"+firstID];XCTAssertTrue(button.isEnabled);button.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));XCTAssertTrue(app.alerts.firstMatch.staticTexts.element(boundBy:1).label.contains("未確定"));app.alerts.firstMatch.buttons["取り込む"].tap()
        let done=NSPredicate(format:"label CONTAINS %@","追加済み");expectation(for:done,evaluatedWith:button);waitForExpectations(timeout:20)
        shot("catalog-imported")
        button.tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));XCTAssertTrue(app.alerts.firstMatch.staticTexts.element(boundBy:1).label.contains("別の登録"));app.alerts.firstMatch.buttons["キャンセル"].tap()
        XCTAssertTrue(button.label.contains("追加済み"))
        app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@","詳細 ")).firstMatch.tap();shot("catalog-details");app.navigationBars.buttons["閉じる"].tap()
        app.navigationBars.buttons.element(boundBy:0).tap();XCTAssertTrue(app.buttons["IrodoriCatalogEntry"].waitForExistence(timeout:5))
        app.terminate()
    }
    func testLAN56FromSpeechSettingsSelectionModeEntry() {let app=open(settings:false);shot("catalog-56-from-speaker-settings");app.terminate()}
    private func catalogPositions(_ app:XCUIApplication)->[String:CGFloat] {
        let bounds=app.frame
        var values:[String:CGFloat]=[:]
        for button in app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriCatalogPreview-")).allElementsBoundByIndex {
            let frame=button.frame
            if frame.height>0,frame.minY>bounds.minY+150,frame.maxY<bounds.maxY-60 {values[button.identifier]=frame.minY}
        }
        return values
    }
    private func assertCatalogPositions(_ app:XCUIApplication,_ before:[String:CGFloat],_ phase:String) {
        let after=catalogPositions(app);let common=Set(before.keys).intersection(after.keys)
        print("CATALOG_POSITIONS",phase,"before",before,"after",after)
        shot("scroll-"+phase)
        XCTAssertFalse(common.isEmpty,"Visible rows lost: "+phase)
        for key in common {XCTAssertEqual(after[key]!,before[key]!,accuracy:2,"Visible row moved: "+key+" "+phase)}
    }
    func testCatalogMiddleAndLowerRowsKeepPositionAcrossImportPreviewCompletionAndCancel() {
        let app=open(settings:true)
        let targets=["3a51d98c-4849-4c7b-98d6-a48a8377fb6f","af0a9275-116c-4eb1-bad2-c8fec97b82a6"]
        for (n,id) in targets.enumerated() {
            let preview=app.buttons["IrodoriCatalogPreview-"+id]
            for _ in 0..<25 {if preview.exists && preview.isHittable && preview.frame.minY>180 && preview.frame.maxY<app.frame.maxY-70 {break};app.swipeUp()}
            XCTAssertTrue(preview.exists && preview.isHittable)
            let before=catalogPositions(app);XCTAssertFalse(before.isEmpty);shot("scroll-before-import-"+String(n))
            let action=app.buttons["IrodoriCatalogImport-"+id];action.tap()
            XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));app.alerts.firstMatch.buttons["取り込む"].tap()
            expectation(for:NSPredicate(format:"label CONTAINS %@","追加済み"),evaluatedWith:action);waitForExpectations(timeout:15)
            assertCatalogPositions(app,before,"imported-"+String(n))
            preview.tap();XCTAssertTrue(preview.label.contains("停止"));Thread.sleep(forTimeInterval:0.6)
            assertCatalogPositions(app,before,"preview-playing-"+String(n))
            if n==0 {
                if preview.label.contains("停止") {preview.tap()}
                assertCatalogPositions(app,before,"preview-stopped")
                let other=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","IrodoriCatalogPreview-")).allElementsBoundByIndex.first { $0.identifier != preview.identifier && $0.isHittable && $0.frame.minY>180 && $0.frame.maxY<app.frame.maxY-70 }
                if let other {other.tap();Thread.sleep(forTimeInterval:0.4);assertCatalogPositions(app,before,"other-preview");if other.label.contains("停止"){other.tap()}}
            } else {
                expectation(for:NSPredicate(format:"NOT (label CONTAINS %@)","停止"),evaluatedWith:preview);waitForExpectations(timeout:10)
                assertCatalogPositions(app,before,"preview-ended")
            }
            action.tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));app.alerts.firstMatch.buttons["キャンセル"].tap()
            assertCatalogPositions(app,before,"repeat-cancel-"+String(n))
        }
        app.terminate()
    }

    func testMissingVoiceReloadClearsStaleSelectionAndRetry() {
        let app=open(settings:true,missing:true)
        app.buttons["IrodoriCatalogBatchSelect"].tap()
        app.buttons["IrodoriCatalogSelect-missing-voice"].tap()
        print("REMOVED SELECTION HIERARCHY "+app.debugDescription)
        shot("catalog-removed-selected-before-fetch")
        let selectedImport=app.buttons["IrodoriCatalogBatchImport"];XCTAssertTrue(selectedImport.isEnabled);XCTAssertTrue(selectedImport.label.contains("1件"));selectedImport.tap()
        let confirm = app.buttons["IrodoriCatalogBatchConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout:5));confirm.tap()
        let failure=app.alerts.firstMatch;XCTAssertTrue(failure.waitForExistence(timeout:8))
        XCTAssertTrue(failure.staticTexts.allElementsBoundByIndex.contains { $0.label.contains("削除または更新") })
        shot("catalog-404-reload-guidance");failure.buttons["OK"].tap()
        let reload=app.buttons["IrodoriCatalogReload"];XCTAssertTrue(reload.waitForExistence(timeout:3));reload.tap()
        let get=app.buttons["IrodoriCatalogBatchImport"]
        let zero=NSPredicate(format:"label CONTAINS %@", "0件");expectation(for:zero,evaluatedWith:get);waitForExpectations(timeout:10)
        XCTAssertFalse(get.isEnabled);XCTAssertFalse(app.buttons["IrodoriCatalogSelect-missing-voice"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@","未完了")).firstMatch.exists)
        shot("catalog-reload-cleared-removed-selection");app.terminate()
    }
}

final class AIConnectionSettingsUITests:XCTestCase {
    private func launch(_ extra:[String]=[])->XCUIApplication {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-AIConnectionTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]+extra
        app.launch();XCTAssertTrue(app.buttons["AIConnectionAdd"].waitForExistence(timeout:20));return app
    }
    func testAddHasNoNameOrClientInputAndDoesNotStartLogin() {
        let app=launch()
        XCTAssertFalse(app.textFields["AIConnectionName"].exists);XCTAssertFalse(app.textFields["AIConnectionClientID"].exists)
        app.buttons["AIConnectionAdd"].tap();XCTAssertTrue(app.staticTexts["ChatGPT"].waitForExistence(timeout:3))
        XCTAssertFalse(app.buttons["AIConnectionCancel"].exists);XCTAssertFalse(app.alerts.firstMatch.exists)
        app.buttons["AIConnectionAdd"].tap();XCTAssertTrue(app.staticTexts["ChatGPT(2)"].exists)
    }
    func testCanRemoveBothUnregisteredChatGPTConnectionsWithoutSigningIn() {
        checkDeletingUnregisteredConnections()
    }
    func testLegacyCanRemoveBothUnregisteredChatGPTConnectionsWithoutSigningIn() {
        checkDeletingUnregisteredConnections(["-AIUseLegacyPresentation"])
    }
    private func checkDeletingUnregisteredConnections(_ extra: [String] = []) {
        let app = launch(["-AIConnectionTestingModels"] + extra)
        let add = app.buttons["AIConnectionAdd"]
        add.tap()
        add.tap()
        XCTAssertTrue(app.staticTexts["ChatGPT(2)"].waitForExistence(timeout: 5))
        let edit = app.buttons["AIConnectionEditList"]
        edit.tap()
        XCTAssertEqual(app.buttons.matching(identifier: "AIConnectionEditDelete").count, 2)
        for name in ["ChatGPT(2)", "ChatGPT"] {
            let delete = app.buttons.matching(identifier: "AIConnectionEditDelete")
                .matching(NSPredicate(format: "label == %@", name + "を削除")).firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5))
            delete.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            alert.buttons["削除"].tap()
            XCTAssertTrue(app.staticTexts[name].waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(app.staticTexts["検証用ChatGPT"].exists)
        XCTAssertFalse(edit.exists)
    }

    func testUnregisteredConnectionRequiresExplicitConfirmationAndBackWorks() {
        let app=launch();app.buttons["AIConnectionAdd"].tap();app.staticTexts["ChatGPT"].tap()
        XCTAssertFalse(app.textFields["AIConnectionClientID"].exists)
        XCTAssertTrue(app.buttons["AIConnectionNewRegistration"].waitForExistence(timeout:5))
        app.buttons["AIConnectionNewRegistration"].tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3))
        app.alerts.buttons["キャンセル"].tap();XCTAssertFalse(app.buttons["AIConnectionCancel"].exists)
        app.navigationBars.buttons.element(boundBy:0).tap();XCTAssertTrue(app.buttons["AIConnectionAdd"].waitForExistence(timeout:3))
    }
    func testSavedRegistrationShowsReuseAndModelEffortResets() {
        let app=launch(["-AIConnectionTestingModels"]);app.staticTexts["検証用ChatGPT"].tap()
        XCTAssertTrue(app.buttons["AIConnectionReuse"].exists);XCTAssertFalse(app.buttons["AIConnectionNewRegistration"].exists)
        XCTAssertTrue(app.buttons["AIConnectionEffort"].exists)
        app.buttons["AIConnectionModel"].tap();app.buttons["検証モデルB"].tap()
        XCTAssertFalse(app.buttons["AIConnectionEffort"].exists)
        app.buttons["AIConnectionModel"].tap();app.buttons["検証モデルA"].tap()
        XCTAssertTrue(app.buttons["AIConnectionEffort"].exists)
        XCTAssertTrue(app.staticTexts["モデルの標準"].exists)
    }
}

final class AIInferenceUITests:XCTestCase {
    private func launch(_ extra:[String]=[])->XCUIApplication {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-AIAnalysisTesting","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]+extra
        app.launch();XCTAssertTrue(app.staticTexts["AIAnalysisScope"].waitForExistence(timeout:20));return app
    }
    private func send(_ app:XCUIApplication) {
        let start=app.buttons["AIAnalysisStart"]
        for _ in 0..<5{if start.isHittable{break};app.swipeUp()}
        start.tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));app.alerts.buttons["送信して推測"].tap()
    }
    func testNoConnectionRoutesToSettingsWithoutSending() {
        let app=launch(["-AIAnalysisTestingNoConnection"])
        XCTAssertFalse(app.buttons["AIAnalysisStart"].isEnabled)
        app.buttons["AIの接続設定へ"].tap();XCTAssertTrue(app.buttons["AIConnectionAdd"].waitForExistence(timeout:3))
        app.navigationBars.buttons.element(boundBy:0).tap();XCTAssertTrue(app.buttons["AIAnalysisStart"].exists)
    }
    private func reveal(_ app:XCUIApplication,_ element:XCUIElement) {
        for attempt in 0..<20 {
            if element.exists {
                let frame=element.frame,screen=app.windows.firstMatch.frame
                if element.isHittable{return}
                if frame.height>0 && frame.midY>screen.minY+100 && frame.midY<screen.maxY-45 {return}
                if frame.height>0 && frame.midY<screen.minY+100 {app.swipeDown()} else{app.swipeUp()}
            } else if attempt<10 {app.swipeUp()} else{app.swipeDown()}
        }
    }
    func testDialoguePreviewProtectsSavedAndRequiresSelectedApply() {
        checkDialoguePreview()
    }
    func testLegacyDialoguePreviewSendsAndAppliesOnePage() {
        checkDialoguePreview(["-AIUseLegacyPresentation"])
    }
    private func checkDialoguePreview(_ extra: [String] = []) {
        let app=launch(extra);send(app);XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        if !extra.isEmpty {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "ios15-dialogue-ai-review"; image.lifetime = .keepAlways; add(image)
        }
        let protected=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","「こんにちは」")).firstMatch
        reveal(app,protected);XCTAssertTrue(protected.exists);XCTAssertFalse(protected.isEnabled)
        let chosen=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","「おはよう」")).firstMatch
        reveal(app,chosen);XCTAssertTrue(chosen.exists);XCTAssertTrue(chosen.isEnabled);chosen.tap()
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);XCTAssertTrue(apply.exists);XCTAssertTrue(apply.isEnabled);apply.tap()
        let notice=app.alerts["保存しました"];XCTAssertTrue(notice.waitForExistence(timeout:3))
        XCTAssertTrue(notice.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("割り当てを1件追加")});notice.buttons["OK"].tap()
        if !extra.isEmpty {
            XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
            return
        }
        let message=app.staticTexts["AIAnalysisMessage"];reveal(app,message);XCTAssertTrue(message.exists);XCTAssertFalse(apply.isEnabled)
        XCTAssertFalse(app.alerts["保存しました"].exists)
    }
    func testFirstPageEnrichmentIsExplicitAndCancelDoesNotSend() {
        let app=launch(["-AIAnalysisTestingPeople"])
        app.buttons["AIAnalysisFirstPage"].tap()
        app.buttons["AIAnalysisStart"].tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3))
        XCTAssertTrue(app.alerts.firstMatch.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("第1ページ")})
        app.alerts.buttons["キャンセル"].tap();XCTAssertFalse(app.buttons["AIAnalysisApply"].exists)
        send(app);let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);XCTAssertTrue(apply.exists);XCTAssertFalse(apply.isEnabled)
    }
    func testCancelDuringWorkDoesNotShowLateApply() {
        let app=launch(["-AIAnalysisTestingSlow"]);send(app)
        XCTAssertTrue(app.staticTexts["AIAnalysisKeepOpen"].exists)
        let cancel=app.buttons["AIAnalysisCancel"];XCTAssertTrue(cancel.waitForExistence(timeout:3));cancel.tap()
        Thread.sleep(forTimeInterval:2);XCTAssertFalse(app.buttons["AIAnalysisApply"].exists);XCTAssertTrue(app.buttons["AIAnalysisStart"].isEnabled)
    }
}


extension AIConnectionSettingsUITests {
    func testCompatibleSetupStoresNormalizedURLWithoutCallingServer() {
        checkCompatibleSetup()
    }
    func testLegacyCompatibleSetupStoresURLAndShowsEditableConnection() {
        checkCompatibleSetup(["-AIUseLegacyPresentation"])
    }
    private func checkCompatibleSetup(_ extra: [String] = []) {
        let app=launch(extra);app.buttons["AICompatibleAdd"].tap()
        let url=app.textFields["AICompatibleURL"];XCTAssertTrue(url.waitForExistence(timeout:3));url.tap();url.typeText("http://192.168.1.22:1234/proxy/")
        app.buttons["AICompatibleSave"].tap()
        let row=app.staticTexts["互換API接続先"];XCTAssertTrue(row.waitForExistence(timeout:3))
        if !extra.isEmpty {
            let edit = app.buttons["AIConnectionEditList"]
            XCTAssertTrue(edit.isHittable)
            XCTAssertFalse(app.navigationBars.buttons["AIConnectionEditList"].exists)
            edit.tap()
            XCTAssertTrue(app.buttons["AIConnectionEditDelete"].isHittable)
            edit.tap()
        }
        row.tap()
        XCTAssertEqual(app.textFields["AICompatibleURL"].value as? String,"http://192.168.1.22:1234/proxy/v1")
        XCTAssertFalse(app.buttons["AIConnectionNewRegistration"].exists)
        if !extra.isEmpty {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "ios15-compatible-connection-settings"; image.lifetime = .keepAlways; add(image)
        }
    }
}


extension AIInferenceUITests {
    func testLargeTextSendDisclosureCanBeCancelledWithoutMutation() {
        let app=launch(["-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"])
        let start=app.buttons["AIAnalysisStart"]
        for _ in 0..<12 {if start.isHittable{break};app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3))
        app.alerts.buttons["キャンセル"].tap();XCTAssertFalse(app.buttons["AIAnalysisApply"].exists)
    }
}


extension ManualDialogueUITests {
    func testAIEntryFromDialogueAndPeopleUsesExistingPageWithoutSending() {
        let app=launch()
        let ai=app.buttons["ManualDialogueAI"];XCTAssertTrue(ai.exists);ai.tap()
        XCTAssertTrue(app.buttons["AIAnalysisStart"].waitForExistence(timeout:5));XCTAssertFalse(app.buttons["AIAnalysisFirstPage"].exists)
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(app.buttons["人物・声"].waitForExistence(timeout:3));app.buttons["人物・声"].tap()
        let peopleAI=app.buttons["ManualPeopleAI"];XCTAssertTrue(peopleAI.waitForExistence(timeout:3));peopleAI.tap()
        XCTAssertTrue(app.buttons["AIAnalysisFirstPage"].waitForExistence(timeout:5));XCTAssertFalse(app.alerts.firstMatch.exists)
        app.navigationBars.buttons.element(boundBy:0).tap();XCTAssertTrue(app.tables["ManualDialoguePeople"].waitForExistence(timeout:3))
    }
}


extension AIConnectionSettingsUITests {
    func testInferenceTimeoutMinutesCanBeSavedAndReopenedWithoutAuthentication() {
        let app=launch();app.buttons["AIConnectionAdd"].tap();app.staticTexts["ChatGPT"].tap()
        let field=app.textFields["AIInferenceTimeoutMinutes"]
        for _ in 0..<5 {if field.isHittable{break};app.swipeUp()}
        XCTAssertTrue(field.isHittable);XCTAssertEqual(field.value as? String,"3.0")
        field.tap()
        field.typeKey("a",modifierFlags:.command)
        field.typeText("30")
        XCTAssertEqual(field.value as? String,"30")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let done = app.buttons["AIConnectionKeyboardDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let header = app.staticTexts["AIInferenceTimeoutHeader"]
        XCTAssertTrue(header.isHittable)
        header.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["AIInferenceTimeoutSave"].exists)
        app.navigationBars.buttons.element(boundBy:0).tap();app.staticTexts["ChatGPT"].tap()
        for _ in 0..<5 {if field.isHittable{break};app.swipeUp()}
        XCTAssertEqual(field.value as? String,"30.0")
        XCTAssertFalse(app.buttons["AIConnectionCancel"].exists)
    }
}


extension AIConnectionSettingsUITests {
    func testInvalidTimeoutExitShowsNoticeAndRetainsPreviousValue() {
        let app=launch();app.buttons["AIConnectionAdd"].tap();app.staticTexts["ChatGPT"].tap()
        let field=app.textFields["AIInferenceTimeoutMinutes"]
        for _ in 0..<6 {if field.isHittable{break};app.swipeUp()}
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        field.typeKey("a",modifierFlags:.command)
        field.typeText("0")
        XCTAssertEqual(field.value as? String,"0")
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:5));app.alerts.buttons["OK"].tap()
        app.staticTexts["ChatGPT"].tap()
        for _ in 0..<6 {if field.isHittable{break};app.swipeUp()}
        XCTAssertEqual(field.value as? String,"3.0")
    }
    func testTimeoutDraftSurvivesChildEditorCancellation() {
        let app=launch(["-AIConnectionTestingCompatible","-AIConnectionTestingSlow"]);app.staticTexts["互換API接続先"].tap()
        let field=app.textFields["AIInferenceTimeoutMinutes"]
        for _ in 0..<8{if field.isHittable{break};app.swipeUp()}
        replaceDraft(app,field,text:"60")
        let refresh=app.buttons["AICompatibleModels"]
        for _ in 0..<8{if refresh.isHittable{break};app.swipeDown()};refresh.tap()
        let test=app.buttons["AICompatibleTest"];expectation(for:NSPredicate(format:"enabled == true"),evaluatedWith:test);waitForExpectations(timeout:5)
        test.tap();app.alerts.buttons["送信して確認"].tap()
        let cancel=app.buttons["AIConnectionTestCancel"];XCTAssertTrue(cancel.waitForExistence(timeout:5));cancel.tap()
        for _ in 0..<8{if field.isHittable{break};app.swipeUp()};XCTAssertEqual(field.value as? String,"60")
        app.navigationBars.buttons.element(boundBy:0).tap();app.staticTexts["互換API接続先"].tap()
        for _ in 0..<8{if field.isHittable{break};app.swipeUp()};XCTAssertEqual(field.value as? String,"60.0")
    }
}


extension AIConnectionSettingsUITests {
    func testExplicitCompatibleBackendAndFallbackRemainVisibleWithoutNetwork() {
        let app=launch();app.buttons["AICompatibleAdd"].tap()
        let url=app.textFields["AICompatibleURL"];XCTAssertTrue(url.waitForExistence(timeout:3));url.tap();url.typeText("https://example.invalid/prefix")
        let done = app.buttons["AIConnectionKeyboardDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        let backend=app.buttons["AICompatibleBackend"]
        for _ in 0..<5 {if backend.isHittable{break};app.swipeUp()}
        backend.tap();app.buttons["標準のOpenAI互換"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        let fallback=app.textFields["AICompatibleContextFallback"]
        for _ in 0..<5 where !fallback.isHittable { app.swipeUp() }
        XCTAssertTrue(fallback.isHittable)
        fallback.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 4) else {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTFail("Numeric keyboard did not open")
            return
        }
        fallback.typeText("32768")
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        app.buttons["AICompatibleSave"].tap();app.staticTexts["互換API接続先"].tap()
        let capacity=app.staticTexts["AIConnectionEffectiveContext"]
        for _ in 0..<8 {if capacity.exists{break};app.swipeUp()}
        XCTAssertTrue(capacity.label.replacingOccurrences(of:",",with:"").contains("32768"),capacity.label);XCTAssertTrue(capacity.label.contains("使用元: 手動の予備値"))
        let refresh=app.buttons["AICompatibleCapacityRefresh"];XCTAssertFalse(refresh.exists)
        let unified=app.buttons["AICompatibleModels"];for _ in 0..<8{if unified.isHittable{break};app.swipeDown()};XCTAssertTrue(unified.isHittable)
        let image=XCTAttachment(screenshot:XCUIScreen.main.screenshot());image.name="connection-flat-information";image.lifetime = .keepAlways;add(image)
    }
}
extension AIInferenceUITests {
    func testFetchedCapacityIsShownBeforeInferenceAndCancelDiscardsLateResult() {
        let app=launch(["-AIAnalysisTestingSlow","-AIAnalysisTestingCapacity"]);send(app)
        let capacity=app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH %@","コンテキスト:")).firstMatch
        let predicate=NSPredicate(format:"label CONTAINS %@ OR label CONTAINS %@","32768","32,768")
        expectation(for:predicate,evaluatedWith:capacity);waitForExpectations(timeout:3)
        XCTAssertTrue(app.staticTexts["AIAnalysisKeepOpen"].exists)
        app.buttons["AIAnalysisCancel"].tap();XCTAssertFalse(app.buttons["AIAnalysisApply"].exists)
    }
}


extension AIConnectionSettingsUITests {
    func testChatGPTContextFallbackSavesOnExitWithoutLogin() {
        let app=launch();app.buttons["AIConnectionAdd"].tap();app.staticTexts["ChatGPT"].tap()
        let field=app.textFields["AIChatGPTContextFallback"]
        for _ in 0..<8{if field.isHittable{break};app.swipeUp()};field.tap();field.typeText("32768")
        app.navigationBars.buttons.element(boundBy:0).tap();app.staticTexts["ChatGPT"].tap()
        for _ in 0..<8{if field.isHittable{break};app.swipeUp()};XCTAssertEqual(field.value as? String,"32768")
        XCTAssertFalse(app.buttons["AIConnectionCancel"].exists)
    }
}


extension ManualDialogueUITests {
    func testPeopleAndAIActionsStayDirectWithBackButtonAcrossOrientations() {
        let app=launch(["-ManualDialogueUITestingNavigation"])
        defer{XCUIDevice.shared.orientation = .portrait}
        for orientation in [UIDeviceOrientation.portrait,.landscapeLeft] {
            XCUIDevice.shared.orientation=orientation
            let portrait=orientation == .portrait
            let geometry=NSPredicate{_,_ in portrait ? app.windows.firstMatch.frame.height>app.windows.firstMatch.frame.width : app.windows.firstMatch.frame.width>app.windows.firstMatch.frame.height}
            expectation(for:geometry,evaluatedWith:nil);waitForExpectations(timeout:5)
            let people=app.navigationBars.buttons["ManualDialoguePeople"],ai=app.navigationBars.buttons["ManualDialogueAI"]
            XCTAssertTrue(people.isHittable);XCTAssertTrue(ai.isHittable)
            XCTAssertFalse(app.navigationBars.buttons["セリフの割り当て一覧"].exists)
            screenshot(app,portrait ? "dialogue-nav-portrait":"dialogue-nav-landscape")
            people.tap();XCTAssertTrue(app.tables["ManualDialoguePeople"].waitForExistence(timeout:3));back(app)
            XCTAssertTrue(ai.isHittable);ai.tap()
            XCTAssertTrue(app.navigationBars["AIでセリフ話者を推測"].waitForExistence(timeout:3));back(app)
            XCTAssertTrue(quote(app,0).waitForExistence(timeout:3))
        }
    }
}


extension AIInferenceUITests {
    func testScrolledPreviewApplyShowsOneModalAndOKKeepsApplyDisabled() {
        let app=launch(["-AIAnalysisTestingLongPreview"]);send(app);XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        let chosen=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","人工の確認用セリフ11です")).firstMatch
        reveal(app,chosen);XCTAssertTrue(chosen.isEnabled);chosen.tap()
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);XCTAssertTrue(apply.isEnabled);apply.tap()
        let notice=app.alerts["保存しました"];XCTAssertTrue(notice.waitForExistence(timeout:3))
        XCTAssertTrue(notice.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("割り当てを1件追加")})
        notice.buttons["OK"].tap();XCTAssertFalse(apply.isEnabled)
        Thread.sleep(forTimeInterval:0.3);XCTAssertFalse(app.alerts["保存しました"].exists)
    }
    func testPeopleApplyShowsExplicitNewPersonCountModal() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople"]);send(app)
        let candidate=app.buttons["AIPersonAction-0-p0"];reveal(app,candidate);candidate.tap();app.buttons["新しい人物として追加"].tap()
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);apply.tap()
        let notice=app.alerts["保存しました"];XCTAssertTrue(notice.waitForExistence(timeout:3))
        XCTAssertTrue(notice.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("新しい人物を3人追加")})
        notice.buttons["OK"].tap();XCTAssertFalse(apply.isEnabled)
    }
}


extension AIInferenceUITests {
    func testAliasActionDefaultsToDiscardAndShowsAliasCount() {checkAliasAction([])}
    func testAliasActionLandscapeShowsGroupedCandidate() {
        XCUIDevice.shared.orientation = .landscapeLeft;defer{XCUIDevice.shared.orientation = .portrait};checkAliasAction([])
    }
    func testAliasActionLargeTextWrapsAndKeepsSelectedTargetVisible() {checkAliasAction(["-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"])}
    private func checkAliasAction(_ extra:[String]) {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingAliases"]+extra);send(app)
        let action=app.buttons["AIPersonAction-0-p0"];reveal(app,action);XCTAssertTrue(action.exists)
        XCTAssertEqual(action.value as? String,"新しい人物として追加")
        let apply=app.buttons["AIAnalysisApply"];XCTAssertTrue(apply.isEnabled)
        action.tap();app.buttons["不採用"].tap();XCTAssertFalse(apply.isEnabled)
        action.tap();app.buttons["既存人物の別名として登録…"].tap();XCTAssertTrue(app.buttons["AIAliasTarget-p-a"].waitForExistence(timeout:3));app.buttons["AIAliasTarget-p-a"].tap()
        XCTAssertTrue(NSPredicate(format:"value == %@","別名として登録: 花子").evaluate(with:action) || XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","別名として登録: 花子"),object:action)],timeout:3) == .completed,app.debugDescription)
        reveal(app,action);XCTAssertEqual(action.value as? String,"別名として登録: 花子");reveal(app,apply);XCTAssertTrue(apply.isEnabled);apply.tap()
        let alert=app.alerts["保存しました"];XCTAssertTrue(alert.waitForExistence(timeout:3))
        XCTAssertTrue(alert.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("別名を1件追加") && $0.label.contains("新しい人物を0人追加")})
        alert.buttons["OK"].tap();XCTAssertFalse(apply.isEnabled)
        let shot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());shot.name="alias-proposal-result";shot.lifetime = .keepAlways;add(shot)
    }
    func testWaitingModalBlocksNavigationSwipeAndCancelRestoresInteraction() {checkWaitingModal([])}
    func testPeopleWaitingModalLargeTextKeepsCancelVisible() {checkWaitingModal(["-AIAnalysisTestingPeople","-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"])}
    private func checkWaitingModal(_ extra:[String]) {
        let app=launch(["-AIAnalysisTestingSlow","-AIAnalysisTestingModalHold"]+extra);send(app)
        let waiting=app.staticTexts["AIに問い合わせています"],cancel=app.buttons["キャンセル"]
        if !waiting.waitForExistence(timeout:5){print("WAIT_MODAL_ELEMENTS",app.debugDescription)}
        XCTAssertTrue(waiting.exists);XCTAssertTrue(cancel.exists)
        let screenshot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());screenshot.name="inference-wait-modal";screenshot.lifetime = .keepAlways;add(screenshot)
        app.swipeDown();XCTAssertTrue(waiting.exists)
        cancel.tap();XCTAssertTrue(app.buttons["AIAnalysisStart"].waitForExistence(timeout:3));XCTAssertTrue(app.buttons["AIAnalysisStart"].isEnabled)
        XCTAssertFalse(waiting.exists);XCTAssertFalse(app.buttons["AIAnalysisApply"].exists)
        send(app);XCTAssertTrue(cancel.waitForExistence(timeout:3));cancel.tap()
        Thread.sleep(forTimeInterval:2);XCTAssertFalse(app.buttons["AIAnalysisApply"].exists)
    }
}
extension ManualDialogueUITests {
    func testExistingPenEditsAliasesAndReopensWithoutChangingVoice() {
        let app=launch();addPerson(app,"人工の人物")
        app.buttons["ManualPersonRename-0"].tap()
        let name=app.textFields["ManualCharacterName"],aliases=app.textViews["ManualCharacterAliases"]
        XCTAssertTrue(name.waitForExistence(timeout:3));XCTAssertEqual(name.value as? String,"人工の人物")
        aliases.tap();aliases.typeText("人工の別名\n人工の呼称")
        app.buttons["ManualCharacterSave"].tap()
        XCTAssertTrue(app.buttons["ManualPersonRename-0"].waitForExistence(timeout:3));app.buttons["ManualPersonRename-0"].tap()
        XCTAssertTrue(aliases.waitForExistence(timeout:3));XCTAssertEqual(aliases.value as? String,"人工の別名\n人工の呼称")
        XCTAssertEqual(name.value as? String,"人工の人物")
        let shot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());shot.name="character-alias-editor";shot.lifetime = .keepAlways;add(shot)
        back(app);app.tables.staticTexts["人工の人物"].tap()
        XCTAssertTrue(app.searchFields["SharedSpeakerSearch"].waitForExistence(timeout:3))
    }
}


extension AIConnectionSettingsUITests {
    func testConnectionNameExitSaveTitleAndInvalidDraft() {
        let app=launch();app.buttons["AIConnectionAdd"].tap();app.staticTexts["ChatGPT"].tap()
        let name=app.textFields["AIConnectionEditName"];XCTAssertTrue(name.waitForExistence(timeout:3));name.tap();name.typeKey("a",modifierFlags:.command);name.typeText("人工の接続")
        XCTAssertFalse(app.buttons["名前を保存"].exists);app.navigationBars.buttons.element(boundBy:0).tap()
        app.staticTexts["人工の接続"].tap();XCTAssertTrue(app.navigationBars.staticTexts["AIの接続設定（人工の接続）"].exists)
        name.tap();name.typeKey("a",modifierFlags:.command);name.typeText(XCUIKeyboardKey.delete.rawValue)
        app.navigationBars.buttons.element(boundBy:0).tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));app.alerts.buttons["OK"].tap();app.staticTexts["人工の接続"].tap()
        XCTAssertEqual(name.value as? String,"人工の接続");XCTAssertFalse(app.buttons["AIConnectionCancel"].exists)
    }
    func testCanNameAndDeleteClaudeMessagesCompatibleConnection() {
        let app=launch()
        app.buttons["AICompatibleAdd"].tap()
        let name=app.textFields["AICompatibleNewName"]
        XCTAssertTrue(name.waitForExistence(timeout:5));XCTAssertEqual(name.value as? String,"互換API接続先")
        let picker=app.buttons["AICompatibleBackend"]
        XCTAssertTrue(picker.waitForExistence(timeout:5));picker.tap()
        let claude=app.buttons["Claude Messages互換"]
        XCTAssertTrue(claude.waitForExistence(timeout:5));claude.tap()
        let url=app.textFields["AICompatibleURL"]
        url.tap();url.typeText("https://fixture.invalid")
        name.tap();name.typeKey("a",modifierFlags:.command);name.typeText("oMLX Claude")
        app.buttons["AICompatibleSave"].tap()
        let row=app.cells.containing(.staticText,identifier:"oMLX Claude").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:5));row.swipeLeft()
        app.buttons["AICompatibleDelete"].tap()
        let alert=app.alerts["「oMLX Claude」を削除しますか？"]
        XCTAssertTrue(alert.waitForExistence(timeout:5));alert.buttons["キャンセル"].tap()
        XCTAssertTrue(row.exists);row.swipeLeft();app.buttons["AICompatibleDelete"].tap()
        XCTAssertTrue(alert.waitForExistence(timeout:5));alert.buttons["削除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout:5))
    }

    func testCanDeleteCompatibleConnectionFromEditModeWithoutSwiping() {
        let app=launch(["-AIConnectionTestingCompatible"])
        let edit=app.buttons["AIConnectionEditList"]
        XCTAssertTrue(edit.waitForExistence(timeout:5));XCTAssertEqual(edit.label,"編集")
        XCTAssertTrue(app.staticTexts["登録済みの接続先"].exists)
        XCTAssertTrue(app.staticTexts["接続先を追加"].exists)
        edit.tap();XCTAssertEqual(edit.label,"完了")
        let minus=app.buttons["AIConnectionEditDelete"]
        XCTAssertTrue(minus.waitForExistence(timeout:5));XCTAssertEqual(minus.label,"互換API接続先を削除")
        minus.tap()
        let alert=app.alerts["「互換API接続先」を削除しますか？"]
        XCTAssertTrue(alert.waitForExistence(timeout:5));alert.buttons["削除"].tap()
        XCTAssertTrue(app.staticTexts["登録済みの接続先はありません"].waitForExistence(timeout:5))
        XCTAssertFalse(edit.exists)
    }

    func testAddingLocalHTTPKeyRequiresAnExplicitOptIn() {
        let app=launch()
        app.buttons["AICompatibleAdd"].tap()
        let url=app.textFields["AICompatibleURL"]
        XCTAssertTrue(url.waitForExistence(timeout:5))
        url.tap();url.typeText("http://172.21.139.109:8000")
        let allow=app.buttons["AICompatibleAllowHTTPKey"]
        for _ in 0..<4 where !allow.isHittable { app.swipeUp() }
        XCTAssertTrue(allow.exists); XCTAssertTrue(allow.label.contains("送信を許可"))
        let key=app.secureTextFields.firstMatch
        for _ in 0..<4 where !key.isHittable {app.swipeDown()}
        key.tap();key.typeText("UI_TEST_ONLY")
        app.buttons["AICompatibleSave"].tap()
        let error=app.alerts.firstMatch
        XCTAssertTrue(error.waitForExistence(timeout:5))
        XCTAssertTrue(error.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("HTTPでの送信を許可")})
        error.buttons["OK"].tap()
        for _ in 0..<4 where !allow.isHittable {app.swipeUp()}
        if app.keyboards.firstMatch.exists { app.swipeUp() }
        for _ in 0..<4 where !allow.isHittable {app.swipeDown()}
        XCTAssertTrue(allow.isHittable,app.debugDescription)
        allow.tap()
        let confirmation=app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout:5),app.debugDescription)
        XCTAssertTrue(confirmation.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("暗号化されません")})
        confirmation.buttons["許可する"].tap()
        let enabled=NSPredicate(format:"label CONTAINS %@", "許可を解除")
        expectation(for:enabled,evaluatedWith:allow);waitForExpectations(timeout:5)
        app.buttons["AICompatibleSave"].tap()
        XCTAssertTrue(url.waitForNonExistence(timeout:5))
        app.staticTexts["互換API接続先"].tap()
        for _ in 0..<4 where !allow.isHittable {app.swipeUp()}
        XCTAssertTrue(allow.label.contains("許可を解除"))
    }

    func testCompatibleUnauthorizedRefreshPresentsOKAlertWithoutScrolling() {
        let app=launch(["-AIConnectionTestingCompatible","-AIConnectionTestingUnauthorized"])
        app.staticTexts["互換API接続先"].tap()
        let refresh=app.buttons["AICompatibleModels"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        for _ in 0..<4 where !refresh.isHittable { app.swipeUp() }
        for _ in 0..<2 {
            refresh.tap()
            let alert=app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertEqual(alert.buttons.count, 1)
            XCTAssertTrue(alert.staticTexts.allElementsBoundByIndex.contains { $0.label.contains("HTTP 401/403") })
            alert.buttons["OK"].tap()
            XCTAssertFalse(alert.exists)
        }
    }
    func testValidatedRefreshEnablesShortTestAndEndpointEditInvalidatesIt() {
        let app=launch(["-AIConnectionTestingCompatible"]);app.staticTexts["互換API接続先"].tap()
        let test=app.buttons["AICompatibleTest"];XCTAssertTrue(test.waitForExistence(timeout:3));XCTAssertFalse(test.isEnabled)
        app.buttons["AICompatibleModels"].tap();expectation(for:NSPredicate(format:"enabled == true"),evaluatedWith:test);waitForExpectations(timeout:5)
        test.tap();app.alerts.buttons["送信して確認"].tap()
        let result=app.alerts["接続テスト"];XCTAssertTrue(result.waitForExistence(timeout:6));XCTAssertTrue(result.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("一致を確認")});result.buttons["OK"].tap()
        app.swipeDown();let url=app.textFields["AICompatibleURL"];replaceDraft(app,url,text:"https://other-fixture.invalid")
        XCTAssertFalse(test.isEnabled)
        let shot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());shot.name="connection-detail-flat";shot.lifetime = .keepAlways;add(shot)
        app.navigationBars.buttons.element(boundBy:0).tap();app.staticTexts["互換API接続先"].tap();XCTAssertFalse(test.isEnabled)
    }
}


extension AIConnectionSettingsUITests {
    private func replaceDraft(_ app:XCUIApplication,_ field:XCUIElement,text:String) {
        field.tap();field.press(forDuration:1)
        let select=app.descendants(matching:.any).matching(NSPredicate(format:"label IN %@",["すべてを選択","Select All","全てを選択"])).firstMatch
        XCTAssertTrue(select.waitForExistence(timeout:3),app.debugDescription);select.tap()
        field.typeText(XCUIKeyboardKey.delete.rawValue+text);XCTAssertEqual(field.value as? String,text)
    }
}


extension AIInferenceUITests {
    func testFullContextCorrectionCancelToggleAndSelectedApply() {checkContextCorrection([])}
    func testFullContextCorrectionDarkLargeText() {checkContextCorrection(["-AIAnalysisTestingDark","-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"])}
    func testFullContextCorrectionLandscape() {
        XCUIDevice.shared.orientation = .landscapeLeft;defer{XCUIDevice.shared.orientation = .portrait};checkContextCorrection([])
    }
    private func checkContextCorrection(_ extra:[String]) {
        let app=launch(extra);send(app);XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        let quote=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","「おはよう」")).firstMatch
        revealReview(app,quote);XCTAssertTrue(quote.exists);XCTAssertEqual(quote.value as? String,"未採用")
        let id=String(quote.identifier.dropFirst("AIQuote-".count)),pen=app.buttons["AIQuoteEdit-"+id]
        revealReview(app,pen)
        XCTAssertTrue(pen.isHittable);pen.tap();XCTAssertTrue(app.buttons["AIReviewPerson-p-b"].waitForExistence(timeout:3))
        app.buttons["キャンセル"].tap();XCTAssertEqual(quote.value as? String,"未採用");XCTAssertFalse(app.buttons["AIAnalysisApply"].isEnabled)
        pen.tap();app.buttons["AIReviewPerson-p-b"].tap()
        revealReview(app,quote);XCTAssertEqual(quote.value as? String,"採用");XCTAssertTrue(quote.label.contains("太郎"));XCTAssertTrue(quote.label.contains("訂正済み"))
        quote.tap();XCTAssertEqual(quote.value as? String,"未採用");quote.tap()
        let shot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());shot.name="full-context-corrected-review";shot.lifetime = .keepAlways;add(shot)
        app.buttons["AIAnalysisApply"].tap();let result=app.alerts["保存しました"];XCTAssertTrue(result.waitForExistence(timeout:3));XCTAssertTrue(result.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("1件追加")});result.buttons["OK"].tap()
        XCTAssertFalse(app.buttons["AIAnalysisApply"].isEnabled)
    }
    func testUnknownCorrectionSurvivesTerminationAndResumesWithoutInference() {
        let app=launch(["-AIAnalysisTestingUnknown"]);send(app);XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        let quote=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","「おはよう」")).firstMatch
        reveal(app,quote);XCTAssertFalse(quote.isEnabled)
        let pen=app.buttons["AIQuoteEdit-"+String(quote.identifier.dropFirst("AIQuote-".count))];pen.tap();app.buttons["AIReviewPerson-p-b"].tap()
        XCTAssertTrue(quote.isEnabled);XCTAssertEqual(quote.value as? String,"採用")
        app.terminate();app.launchArguments.append("-AIReviewTestingRetain");app.launch()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8));app.buttons["AIReviewResume"].tap()
        XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8));revealReview(app,quote)
        XCTAssertEqual(quote.value as? String,"採用");XCTAssertTrue(app.buttons["AIAnalysisApply"].isEnabled)
        app.buttons["AIAnalysisApply"].tap();XCTAssertTrue(app.alerts["保存しました"].waitForExistence(timeout:3));app.alerts.buttons["OK"].tap()
        app.terminate();app.launch();XCTAssertTrue(app.staticTexts["AIAnalysisScope"].waitForExistence(timeout:8));XCTAssertFalse(app.buttons["AIReviewResume"].exists)
    }
}


extension AIInferenceUITests {
    private func revealReview(_ app:XCUIApplication,_ element:XCUIElement) {
        let body=app.textViews["AIQuoteReviewText"]
        for attempt in 0..<30 {
            if element.exists && element.isHittable{return}
            // Offscreen virtual elements may exist with CGRect.zero. That is no position,
            // not evidence the quote lies above the viewport.
            let positioned=element.exists && element.frame.height>0
            let above=positioned ? element.frame.midY < body.frame.minY+body.frame.height/2 : attempt>=15
            let start=body.coordinate(withNormalizedOffset:CGVector(dx:0.85,dy:above ? 0.35 : 0.65))
            let end=body.coordinate(withNormalizedOffset:CGVector(dx:0.85,dy:above ? 0.60 : 0.40))
            start.press(forDuration:0.05,thenDragTo:end)
        }
    }
}


extension AIInferenceUITests {
    func testSavedStaleReviewRemainsReadableAndCanBeExplicitlyDiscarded() {
        let app=launch();send(app)
        XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        app.terminate();app.launchArguments += ["-AIReviewTestingRetain","-AIReviewTestingChangedBody"];app.launch()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8));app.buttons["AIReviewResume"].tap()
        XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        XCTAssertFalse(app.buttons["AIAnalysisApply"].isEnabled)
        let failure = app.alerts["操作を完了できませんでした"]
        XCTAssertTrue(failure.waitForExistence(timeout: 5))
        XCTAssertTrue(failure.staticTexts.allElementsBoundByIndex.contains { $0.label.contains("適用を保留") })
        failure.buttons["OK"].tap()
        app.buttons["接続・送信設定"].tap();app.buttons["以前の推測結果を破棄"].tap()
        XCTAssertTrue(app.alerts["以前の推測結果を破棄しますか？"].waitForExistence(timeout:3));app.alerts.buttons["破棄"].tap()
        XCTAssertFalse(app.buttons["AIReviewResume"].exists)
        XCTAssertTrue(app.buttons["AIAnalysisStart"].isEnabled)
    }
}


extension AIInferenceUITests {
    func testPeopleChoicesSurviveRestartAndClearAfterApply() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople"]);send(app)
        let first=app.buttons["AIPersonAction-0-p0"];reveal(app,first);XCTAssertTrue(first.exists);first.tap();app.buttons["新しい人物として追加"].tap()
        let second=app.buttons["AIPersonAction-0-p1"];reveal(app,second);second.tap();app.buttons["既存人物の別名として登録…"].tap()
        let aliasTarget=app.buttons["AIAliasTarget-p-b"];XCTAssertTrue(app.navigationBars["別名の登録先"].waitForExistence(timeout:3))
        XCTAssertTrue(aliasTarget.waitForExistence(timeout:3));aliasTarget.tap()
        let committed=XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","別名として登録: 太郎"),object:second);XCTAssertEqual(XCTWaiter.wait(for:[committed],timeout:4),.completed)
        app.terminate();app.launchArguments.append("-AIReviewTestingRetain");app.launch()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8));app.buttons["AIReviewResume"].tap()
        reveal(app,first);XCTAssertEqual(first.value as? String,"新しい人物として追加")
        reveal(app,second);XCTAssertEqual(second.value as? String,"別名として登録: 太郎")
        let third=app.buttons["AIPersonAction-0-p2"];reveal(app,third);XCTAssertEqual(third.value as? String,"新しい人物として追加");third.tap();app.buttons["不採用"].tap()
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);apply.tap()
        let success=app.alerts["保存しました"];XCTAssertTrue(success.waitForExistence(timeout:3));XCTAssertTrue(success.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("1人追加") && $0.label.contains("1件追加")});success.buttons["OK"].tap()
        app.terminate();app.launch();XCTAssertTrue(app.staticTexts["AIAnalysisScope"].waitForExistence(timeout:8));XCTAssertFalse(app.buttons["AIReviewResume"].exists)
    }
    func testAddedCharacterAvailableAfterResumeAndCanBeCorrected() {
        let app=launch(["-AIAnalysisTestingUnknown"]);send(app);XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        app.terminate();app.launchArguments += ["-AIReviewTestingRetain","-AIReviewTestingAddedPerson"];app.launch()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8));app.buttons["AIReviewResume"].tap()
        let quote=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","「おはよう」")).firstMatch;revealReview(app,quote)
        app.buttons["AIQuoteEdit-"+String(quote.identifier.dropFirst("AIQuote-".count))].tap()
        XCTAssertTrue(app.buttons["AIReviewPerson-p-c"].waitForExistence(timeout:3));app.buttons["AIReviewPerson-p-c"].tap()
        XCTAssertEqual(quote.value as? String,"採用");XCTAssertTrue(quote.label.contains("次郎"))
    }
    func testNewCharacterModalCancelThenCreatePreservesReview() {
        let app=launch(["-AIAnalysisTestingUnknown"]);send(app);XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        let quote=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","「おはよう」")).firstMatch;revealReview(app,quote)
        app.buttons["AIQuoteEdit-"+String(quote.identifier.dropFirst("AIQuote-".count))].tap()
        app.buttons["AIReviewAddPerson"].tap();let alert=app.alerts["人物追加"];XCTAssertTrue(alert.waitForExistence(timeout:3));alert.buttons["キャンセル"].tap()
        XCTAssertFalse(app.buttons["三郎"].exists)
        app.buttons["AIReviewAddPerson"].tap();let input=alert.textFields.firstMatch;input.tap();input.typeText("三郎");alert.buttons["人物辞書に追加"].tap()
        let person=app.buttons.matching(NSPredicate(format:"label == %@","三郎")).firstMatch;XCTAssertTrue(person.waitForExistence(timeout:4));person.tap()
        XCTAssertEqual(quote.value as? String,"採用");XCTAssertTrue(quote.label.contains("三郎"))
        app.terminate();app.launchArguments.append("-AIReviewTestingRetain");app.launch();app.buttons["AIReviewResume"].tap();XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8));revealReview(app,quote);XCTAssertTrue(quote.label.contains("三郎"))
    }
}


extension ManualDialogueUITests {
    func testPeopleResumeExistsThroughActualManualPeopleEntryAcrossRestart() {
        let app=launch(["-AIAnalysisTestingPeople"])
        app.buttons["人物・声"].tap();app.buttons["ManualPeopleAI"].tap()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8))
        app.terminate();app.launchArguments.removeAll{$0=="-ManualDialogueUITestingReset"};app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20));app.buttons["人物・声"].tap();app.buttons["ManualPeopleAI"].tap()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8));app.buttons["AIReviewResume"].tap()
        let candidate=app.buttons["AIPersonAction-fixture-person"]
        for _ in 0..<8{if candidate.exists{break};app.swipeUp()}
        XCTAssertTrue(candidate.exists)
    }
}
extension AIInferenceUITests {
    func testPeopleUneditedResultResumesAndAliasPickerCanCancel() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingAliases"]);send(app)
        let action=app.buttons["AIPersonAction-0-p0"];reveal(app,action);XCTAssertTrue(action.exists)
        app.terminate();app.launchArguments.append("-AIReviewTestingRetain");app.launch()
        XCTAssertTrue(app.buttons["AIReviewResume"].waitForExistence(timeout:8));app.buttons["AIReviewResume"].tap()
        reveal(app,action);action.tap();app.buttons["既存人物の別名として登録…"].tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout:3));app.searchFields.firstMatch.tap();app.searchFields.firstMatch.typeText("花子")
        XCTAssertTrue(app.buttons["AIAliasTarget-p-a"].exists);XCTAssertFalse(app.buttons["AIAliasTarget-p-b"].exists)
        app.navigationBars.buttons["キャンセル"].tap();reveal(app,action);XCTAssertEqual(action.value as? String,"新しい人物として追加")
    }
    func testExactExistingCandidateIsLabelledWithoutDuplicateAdoption() {
        let app=launch(["-AIAnalysisTestingPeople"]);send(app)
        let label=app.staticTexts["AIPersonRegistered-0-p0"];reveal(app,label);XCTAssertTrue(label.label.contains("登録済み: 花子"))
        XCTAssertFalse(app.buttons["AIPersonAction-0-p0"].exists)
    }
}


extension AIInferenceUITests {
    func testAllAssignedAndEmptyPageBlockInferenceAndStartRechecks() {
        var app=launch(["-AIAnalysisTestingAllAssigned"])
        XCTAssertFalse(app.buttons["AIAnalysisStart"].isEnabled);XCTAssertTrue(app.staticTexts["AIAnalysisAllAssigned"].label.contains("すべて割り当て済み"))
        app.terminate();app=launch(["-AIAnalysisTestingNoQuotes"])
        XCTAssertFalse(app.buttons["AIAnalysisStart"].isEnabled);XCTAssertTrue(app.staticTexts["AIAnalysisAllAssigned"].label.contains("セリフはありません"))
        app.terminate();app=launch(["-AIAnalysisTestingAssignedBeforeSend"]);send(app)
        XCTAssertTrue(app.staticTexts["AIAnalysisAllAssigned"].waitForExistence(timeout:3));XCTAssertFalse(app.buttons["AIAnalysisStart"].isEnabled);XCTAssertFalse(app.otherElements["AIAnalysisWaiting"].exists)
    }
    func testZeroSelectionCanCancelDiscardThenDiscardAndReturn() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingNavigation"]);send(app)
        let discard=app.buttons["AIDiscardAndFinish"];reveal(app,discard);XCTAssertTrue(discard.exists);XCTAssertFalse(app.buttons["AIAnalysisApply"].isEnabled)
        discard.tap();app.alerts.buttons["キャンセル"].tap();XCTAssertTrue(discard.exists)
        discard.tap();app.alerts.buttons["破棄"].tap();XCTAssertTrue(app.navigationBars["人物・声"].waitForExistence(timeout:3));XCTAssertFalse(app.staticTexts["AIAnalysisScope"].exists)
    }
    func testSavedDialoguesOKReturnsAndLongReviewToggleKeepsVisibleQuote() {
        let app=launch(["-AIAnalysisTestingLongPreview","-AIAnalysisTestingNavigation"]);send(app)
        XCTAssertTrue(app.textViews["AIQuoteReviewText"].waitForExistence(timeout:8))
        for index in [18,35] {
            let quote=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","人工の確認用セリフ\(index)です")).firstMatch
            revealReview(app,quote)
            let before=XCTAttachment(screenshot:XCUIScreen.main.screenshot());before.name="before-toggle-target-\(index)";before.lifetime = .keepAlways;add(before)
            XCTAssertTrue(quote.isHittable,app.debugDescription)
            XCTAssertFalse(app.buttons.matching(NSPredicate(format:"label CONTAINS %@","人工の確認用セリフ1です")).firstMatch.isHittable,"Earlier content should be offscreen in this long fixture")
            let identity=quote.identifier,y=quote.frame.midY
            for toggle in 0..<4 {
                quote.tap()
                let value=toggle%2==0 ? "採用" : "未採用"
                XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@",value),object:quote)],timeout:3),.completed)
                XCTAssertEqual(quote.identifier,identity);XCTAssertLessThanOrEqual(abs(quote.frame.midY-y),8);XCTAssertTrue(quote.isHittable)
            }
            let shot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());shot.name="toggle-stable-quote-\(index)";shot.lifetime = .keepAlways;add(shot)
        }
        let last=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","人工の確認用セリフ35です")).firstMatch;last.tap()
        app.buttons["AIAnalysisApply"].tap();let success=app.alerts["保存しました"];XCTAssertTrue(success.waitForExistence(timeout:3));XCTAssertFalse(success.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("既存")});success.buttons["OK"].tap()
        XCTAssertTrue(app.navigationBars["人物・セリフ"].waitForExistence(timeout:3))
    }
    func testPeopleSuccessOKReturnsToPeopleAndPendingExplanationIsVisible() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople","-AIAnalysisTestingNavigation"]);send(app)
        let action=app.buttons["AIPersonAction-0-p0"];reveal(app,action);action.tap();app.buttons["新しい人物として追加"].tap()
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);XCTAssertTrue(apply.isEnabled);apply.tap();let success=app.alerts["保存しました"];XCTAssertTrue(success.waitForExistence(timeout:3));success.buttons["OK"].tap();XCTAssertTrue(app.navigationBars["人物・声"].waitForExistence(timeout:3))
    }
}
extension AIConnectionSettingsUITests {
    func testScopedLogsMovedToConnectionAndCopyButtonReplacesShare() {
        let app=launch(["-AIConnectionTestingModels","-AIConnectionTestingLogs"]);app.staticTexts["検証用ChatGPT"].tap()
        let context=app.textFields["AIChatGPTContextFallback"],timeout=app.textFields["AIInferenceTimeoutMinutes"]
        for _ in 0..<10{if context.isHittable{break};app.swipeUp()};XCTAssertTrue(context.exists);XCTAssertGreaterThan(context.frame.width,30)
        for _ in 0..<6{if timeout.isHittable{break};app.swipeUp()};XCTAssertTrue(timeout.exists)
        let logs=app.buttons["AIリクエストの診断ログ"];for _ in 0..<8{if logs.isHittable{break};app.swipeUp()}
        XCTAssertFalse(app.buttons["接続先不明の以前のログ"].exists)
        logs.tap()
        let own=app.staticTexts["AIResponseLogReason-this-connection"];XCTAssertTrue(own.waitForExistence(timeout:3));XCTAssertFalse(app.staticTexts["AIResponseLogReason-other-connection"].exists);XCTAssertFalse(app.staticTexts["AIResponseLogReason-legacy-unassigned"].exists)
        own.tap();XCTAssertTrue(app.buttons["AIResponseLogCopy"].waitForExistence(timeout:3));XCTAssertEqual(app.buttons["AIResponseLogCopy"].label,"このログをコピー");XCTAssertFalse(app.buttons["このログを共有…"].exists)
        app.buttons["AIResponseLogCopy"].tap()
        let copied=app.staticTexts["AIResponseLogCopied"]
        XCTAssertTrue(copied.waitForExistence(timeout:2))
        app.buttons["AIResponseLogCopy"].tap()
        XCTAssertEqual(app.staticTexts.matching(identifier:"AIResponseLogCopied").count,1)
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:copied)
        waitForExpectations(timeout:5)
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testAIVoiceCandidateHundredSettingsSearchAndSharedSwitch() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-IrodoriVoiceRegistrationUITesting","-SpeakerSettingsPerformanceTesting","-SpeakerSettingsFixtureCount","120","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        let entry=app.cells.containing(.staticText,identifier:"AIが登場人物に割り当てる発話設定を選ぶ").firstMatch;reveal(entry,in:app);entry.tap()
        XCTAssertTrue(app.tables["AIVoiceCandidateList"].waitForExistence(timeout:8))
        let search=app.searchFields["AIVoiceCandidateSearch"];XCTAssertTrue(search.waitForExistence(timeout:5));search.tap();search.typeText("性能検証話者0000")
        let toggle=app.switches["AIVoiceCandidate-性能検証話者0000"];XCTAssertTrue(toggle.waitForExistence(timeout:5));XCTAssertEqual(toggle.value as? String,"0");toggle.tap();XCTAssertEqual(toggle.value as? String,"1")
        search.typeText("\n")
        app.staticTexts["性能検証話者0000"].tap()
        let header=app.cells["SpeakerAI-性能検証話者0000Header"];reveal(header,in:app);header.tap()
        let gender=app.cells.containing(.staticText,identifier:"性別の印象").firstMatch
        for _ in 0..<10{if gender.isHittable{break};app.tables.firstMatch.swipeUp()};XCTAssertTrue(gender.exists);gender.tap()
        let masculine=app.tables.staticTexts["男性的"];XCTAssertTrue(masculine.waitForExistence(timeout:3));masculine.tap()
        let features=app.textViews["SpeakerAI-性能検証話者0000aiVoiceFeatures"];for _ in 0..<12 {if features.exists && features.isHittable{break};app.tables.firstMatch.swipeUp()};XCTAssertTrue(features.exists);features.tap();features.typeText("明るい声")
        screenshot("ai-voice-inline-attributes-120")
        app.terminate()
    }
}

extension AIInferenceUITests {
    func testVoiceRecommendationManualPickerCancelKeepsDraft() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople","-AIAnalysisTestingVoiceRecommendations"]);send(app)
        let voice=app.staticTexts["AIPersonVoice-0-p0"];reveal(app,voice);XCTAssertTrue(voice.waitForExistence(timeout:8));XCTAssertTrue(voice.label.contains("試験の声"))
        let choose=app.buttons["AIPersonChooseVoice-0-p0"];reveal(app,choose);choose.tap()
        XCTAssertTrue(app.buttons["キャンセル"].waitForExistence(timeout:5));app.buttons["キャンセル"].tap()
        XCTAssertTrue(voice.waitForExistence(timeout:5));XCTAssertTrue(voice.label.contains("声の推薦"))
        let image=XCTAttachment(screenshot:app.screenshot());image.name="ai-person-voice-recommendation";image.lifetime = .keepAlways;add(image)
        app.terminate()
    }
}

extension ManualDialogueUITests {
    func testPersonMaintenanceMergeAndConfirmedDeleteCanCancel() {
        let app=launch(["-AppleLanguages","(ja)","-AppleLocale","ja_JP"]);addPerson(app,"Synthetic A")
        app.buttons["ManualPeopleAdd"].tap();let field=app.textFields["ManualDialoguePersonName"];field.tap();field.typeText("Synthetic B");savePersonAlert(app)
        let first=app.buttons["ManualPersonRename-0"];XCTAssertTrue(first.waitForExistence(timeout:3));first.tap()
        let merge=app.buttons["ManualCharacterMerge"];for _ in 0..<5{if merge.isHittable{break};app.swipeUp()};merge.tap()
        XCTAssertTrue(app.tables["ManualPersonMergeTargets"].waitForExistence(timeout:3));app.tables["ManualPersonMergeTargets"].cells.firstMatch.tap()
        let confirm=app.alerts["人物を統合しますか？"];XCTAssertTrue(confirm.waitForExistence(timeout:3));confirm.buttons["キャンセル"].tap()
        XCTAssertTrue(app.tables["ManualPersonMergeTargets"].exists);app.tables["ManualPersonMergeTargets"].cells.firstMatch.tap();confirm.buttons["統合する"].tap()
        XCTAssertTrue(app.tables["ManualDialoguePeople"].waitForExistence(timeout:5));XCTAssertEqual(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","ManualPersonRename-")).count,1)
        app.buttons["ManualPersonRename-0"].tap();let remove=app.buttons["ManualCharacterDelete"];for _ in 0..<5{if remove.isHittable{break};app.swipeUp()};remove.tap()
        let deletion=app.alerts["人物を削除しますか？"];XCTAssertTrue(deletion.waitForExistence(timeout:3));XCTAssertTrue(deletion.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("本文は削除しません")});deletion.buttons["キャンセル"].tap()
        XCTAssertTrue(app.buttons["ManualCharacterDelete"].exists);remove.tap();deletion.buttons["削除する"].tap()
        XCTAssertTrue(app.tables["ManualDialoguePeople"].waitForExistence(timeout:5));XCTAssertFalse(app.buttons["ManualPersonRename-0"].exists)
        screenshot(app,"person-maintenance-after-delete")
    }
}

extension AIInferenceUITests {
    func testExistingUnvoicedPersonOffersExplicitVoiceOnlyAndOtherAuditionIsDisabled() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingVoiceRecommendations"]);send(app)
        let action=app.buttons["AIPersonAction-0-p0"];reveal(app,action);XCTAssertTrue(action.waitForExistence(timeout:8));action.tap();app.buttons["この人物の声だけ採用"].tap()
        let choose=app.buttons["AIPersonChooseVoice-0-p0"];reveal(app,choose);choose.tap();app.buttons["指定しない"].tap()
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);XCTAssertFalse(apply.isEnabled)
        reveal(app,choose);choose.tap();let search=app.searchFields["SharedSpeakerSearch"];XCTAssertTrue(search.waitForExistence(timeout:3));search.tap();search.typeText("試験の声1")
        app.tables.staticTexts["試験の声1"].firstMatch.tap();reveal(app,action);action.tap();app.buttons["この人物の声だけ採用"].tap()
        reveal(app,apply);XCTAssertTrue(apply.isEnabled);apply.tap()
        let saved=app.alerts["保存しました"];XCTAssertTrue(saved.waitForExistence(timeout:3));XCTAssertTrue(saved.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("声を1人に設定")});saved.buttons["OK"].tap()
        app.terminate()
    }
    func testNewPeopleDefaultToAddAndCompetingAuditionButtonsAreDisabled() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople","-AIAnalysisTestingVoiceRecommendations"]);send(app)
        let first=app.buttons["AIPersonAudition-0-p0"];reveal(app,first);XCTAssertTrue(first.waitForExistence(timeout:8));first.tap()
        let second=app.buttons["AIPersonAudition-0-p1"];reveal(app,second);XCTAssertFalse(second.isEnabled)
        reveal(app,first);first.tap();reveal(app,second);XCTAssertTrue(second.isEnabled)
        let apply=app.buttons["AIAnalysisApply"];reveal(app,apply);XCTAssertTrue(apply.isEnabled);apply.tap()
        let saved=app.alerts["保存しました"];XCTAssertTrue(saved.waitForExistence(timeout:3));XCTAssertTrue(saved.staticTexts.allElementsBoundByIndex.contains{$0.label.contains("新しい人物を3人追加")});saved.buttons["OK"].tap()
    }
}


extension IrodoriVoiceRegistrationUITests {
    func testSelectedReferenceVoiceDeleteConfirmsExclusionAndCanCancel() {
        let app=launch();let entry=app.cells["IrodoriVoiceEntry"];reveal(entry,in:app);entry.tap()
        app.buttons["IrodoriBatchSelect"].tap();app.buttons["IrodoriBatchSelectAll"].tap();app.buttons["IrodoriBatchDelete"].tap()
        let remove=app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@","削除できる")).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout:5));XCTAssertTrue(remove.label.contains("2件"));remove.tap()
        let confirm=app.alerts["選択した声を削除しますか？"];XCTAssertTrue(confirm.waitForExistence(timeout:3));confirm.buttons["キャンセル"].tap()
        XCTAssertTrue(remove.exists);remove.tap();confirm.buttons["削除する"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label == %@","削除しました")).firstMatch.waitForExistence(timeout:8));screenshot("reference-voice-bulk-delete-results")
        app.buttons["閉じる"].tap();app.buttons["IrodoriBatchSelect"].tap()
        XCTAssertTrue(app.staticTexts["IrodoriLibraryCurrentVoice"].waitForExistence(timeout:5));XCTAssertEqual(app.staticTexts["IrodoriLibraryCurrentVoice"].label,"登録済みの声A")
    }
}

extension IrodoriRemoteCatalogUITests {
    func testCatalogBatchSelectAllShowsTermsAndCancelDoesNotImport() {
        let app=open(settings:true,batch59:true)
        app.buttons["IrodoriCatalogBatchSelect"].tap()
        app.buttons["未追加を全選択"].tap()
        let get=app.buttons["IrodoriCatalogBatchImport"]
        XCTAssertTrue(get.waitForExistence(timeout:5));XCTAssertTrue(get.isEnabled);get.tap()
        let confirm = app.buttons["IrodoriCatalogBatchConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout:5))
        XCTAssertTrue(app.staticTexts["IrodoriCatalogBatchSelectionCount"].label.contains("59"))
        XCTAssertTrue(app.staticTexts["IrodoriCatalogBatchTerms-0"].isHittable)
        XCTAssertFalse(app.staticTexts["IrodoriCatalogBatchTerms-1"].exists)
        let header = app.navigationBars["選択した声を取得しますか？"]
        header.buttons["キャンセル"].tap()
        XCTAssertTrue(get.waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["IrodoriCatalogBatchCancel"].exists)
        get.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout:5));confirm.tap()
        let progress = app.staticTexts["IrodoriCatalogBatchLiveProgress"]
        XCTAssertTrue(progress.waitForExistence(timeout:5));XCTAssertTrue(progress.label.contains("1 / 59"))
        app.buttons["IrodoriCatalogBatchCancel"].tap()
        XCTAssertTrue(app.buttons["IrodoriCatalogBatchRetry"].waitForExistence(timeout:5))
        app.terminate()
    }
}

extension IrodoriRemoteCatalogUITests {
    func testCatalogBatchFailureShowsOKAndKeepsRetry() {
        let app = open(settings: true, missing: true)
        app.buttons["IrodoriCatalogBatchSelect"].tap()
        app.buttons["未追加を全選択"].tap()
        app.buttons["IrodoriCatalogBatchImport"].tap()
        let confirm = app.buttons["IrodoriCatalogBatchConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let result = app.alerts["取得できた声はありません"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertEqual(result.buttons.count, 1)
        result.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["IrodoriCatalogBatchRetry"].waitForExistence(timeout: 5))
    }
    func testCompactCatalogTrailingActionsDetailsAndBatchCancel() {
        let app=open(settings:true,missing:true),id="missing-voice"
        let preview=app.buttons["IrodoriCatalogPreview-"+id],get=app.buttons["IrodoriCatalogImport-"+id],details=app.buttons["IrodoriCatalogDetails-"+id]
        XCTAssertTrue(preview.waitForExistence(timeout:5));XCTAssertTrue(preview.label.contains("試聴"));XCTAssertTrue(get.label.contains("取り込む"))
        XCTAssertEqual(preview.frame.midY,get.frame.midY,accuracy:1);XCTAssertEqual(get.frame.midY,details.frame.midY,accuracy:1)
        XCTAssertGreaterThanOrEqual(get.frame.minX,preview.frame.maxX-1);XCTAssertGreaterThanOrEqual(details.frame.minX,get.frame.maxX-1)
        XCTAssertGreaterThanOrEqual(preview.frame.width,44);XCTAssertGreaterThanOrEqual(preview.frame.height,44)
        shot("compact-catalog-trailing-icons")
        details.tap();XCTAssertTrue(app.navigationBars.buttons["閉じる"].waitForExistence(timeout:3));app.navigationBars.buttons["閉じる"].tap()
        app.buttons["IrodoriCatalogBatchSelect"].tap();app.buttons["未追加を全選択"].tap()
        let batch=app.buttons["IrodoriCatalogBatchImport"];XCTAssertTrue(batch.isEnabled);XCTAssertTrue(batch.label.contains("1件"));batch.tap()
        let confirm=app.navigationBars["選択した声を取得しますか？"];XCTAssertTrue(confirm.waitForExistence(timeout:5));confirm.buttons["キャンセル"].tap()
        XCTAssertTrue(batch.isEnabled);shot("compact-catalog-selected-cancelled");app.terminate()
    }
    func testCompactCatalogAccessibilityKeepsNamedActionsReachable() {
        let app=open(settings:true,missing:true,largeText:true)
        let details=app.buttons["IrodoriCatalogDetails-missing-voice"]
        for _ in 0..<8 {if details.isHittable{break};app.swipeUp()}
        XCTAssertTrue(details.isHittable);XCTAssertTrue(app.buttons["IrodoriCatalogPreview-missing-voice"].exists);XCTAssertTrue(app.buttons["IrodoriCatalogImport-missing-voice"].exists)
        shot("compact-catalog-accessibility-actions");details.tap();XCTAssertTrue(app.navigationBars.buttons["閉じる"].waitForExistence(timeout:3));app.navigationBars.buttons["閉じる"].tap();app.terminate()
    }
}

extension IrodoriRemoteCatalogUITests {
    func testCompactCatalogIPadLandscapeAndPortrait() {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app=open(settings:true,missing:true)
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width,app.windows.firstMatch.frame.height)
        let preview=app.buttons["IrodoriCatalogPreview-missing-voice"],get=app.buttons["IrodoriCatalogImport-missing-voice"]
        XCTAssertEqual(preview.frame.midY,get.frame.midY,accuracy:1);shot("compact-catalog-ipad-landscape")
        XCUIDevice.shared.orientation = .portrait
        expectation(for:NSPredicate{_,_ in app.windows.firstMatch.frame.width < app.windows.firstMatch.frame.height},evaluatedWith:app)
        waitForExpectations(timeout:5)
        XCTAssertTrue(preview.isHittable);XCTAssertTrue(get.isHittable);XCTAssertEqual(preview.frame.midY,get.frame.midY,accuracy:1)
        shot("compact-catalog-ipad-portrait");app.terminate()
    }
}

extension IrodoriRemoteCatalogUITests {
    func testCatalogTextClippingAuditInIsolation() throws {
        for large in [false,true] {
            let app=open(settings:true,largeText:large,accessibilityFixture:true)
            let target=app.buttons["IrodoriCatalogDetails-ax-other"]
            for _ in 0..<8 {if target.isHittable{break};app.swipeUp()}
            print("CATALOG_AX_CLIP_BEFORE",large,app.debugDescription)
            shot(large ? "clip-before-large":"clip-before-normal")
            if #available(iOS 17,*) {
                try app.performAccessibilityAudit(for:[.textClipped]) {issue in
                    print("CATALOG_AX_CLIP_FINDING",large,issue.element?.identifier ?? "nil",issue.element?.label ?? "nil",issue.element?.frame ?? .zero,issue.detailedDescription)
                    return true
                }
            }
            print("CATALOG_AX_CLIP_AFTER",large,app.debugDescription)
            shot(large ? "clip-after-large":"clip-after-normal")
            app.terminate()
        }
    }
    func testCatalogResultDetailsRetainsFullError() throws {
        let app=open(settings:true,accessibilityFixture:true)
        let detail=app.buttons["IrodoriCatalogDetails-ax-other"]
        for _ in 0..<8 {if detail.isHittable{break};app.swipeUp()}
        detail.tap()
        XCTAssertTrue(app.staticTexts["通信に失敗しました。再試行してください。"].waitForExistence(timeout:3))
        app.terminate()
    }
    private func catalogAudit(_ app:XCUIApplication,_ phase:String)throws {
        if #available(iOS 17,*) {
            try app.performAccessibilityAudit(for:[.sufficientElementDescription,.trait,.hitRegion]) {issue in
                print("CATALOG_AX_AUDIT",phase,issue.auditType.rawValue,issue.element?.identifier ?? "nil",issue.compactDescription,issue.detailedDescription)
                return false
            }
            // Keep visual findings separate from strict screen-reader semantics. This also
            // reports visual findings with target geometry, not a complete audit pass.
            try app.performAccessibilityAudit(for:[.contrast]) {issue in
                print("CATALOG_AX_VISUAL_FINDING",phase,issue.auditType.rawValue,issue.element?.identifier ?? "nil",issue.detailedDescription)
                if let element=issue.element {print("CATALOG_AX_VISUAL_TARGET",phase,"label",element.label,"frame",element.frame,"enabled",element.isEnabled,"type",element.elementType.rawValue)}
                return true
            }
        }
    }
    private func auditCatalogStates(largeText:Bool)throws {
        let app=open(settings:true,largeText:largeText,accessibilityFixture:true)
        let preview=app.buttons["IrodoriCatalogPreview-ax-new"],added=app.buttons["IrodoriCatalogImport-ax-added"]
        for _ in 0..<8 {if preview.isHittable{break};app.swipeUp()}
        XCTAssertEqual(preview.label,"試聴 あ・未追加の声");XCTAssertTrue(preview.isEnabled)
        for _ in 0..<5 {if added.isHittable{break};app.swipeUp()}
        XCTAssertEqual(added.label,"追加済み い・追加済みの声");XCTAssertEqual(added.value as? String,"取得しました")
        let error=app.buttons["IrodoriCatalogImport-ax-other"];for _ in 0..<5{if error.isHittable{break};app.swipeUp()}
        XCTAssertEqual(error.value as? String,"通信に失敗しました。再試行してください。")
        let row=app.cells.containing(.button,identifier:"IrodoriCatalogPreview-ax-other").firstMatch
        XCTAssertEqual(row.staticTexts.firstMatch.label,"う・別の声, 落ち着いた声・丁寧な話し方")
        let identifiers=row.buttons.allElementsBoundByIndex.map(\.identifier)
        XCTAssertEqual(identifiers,["IrodoriCatalogPreview-ax-other","IrodoriCatalogImport-ax-other","IrodoriCatalogDetails-ax-other"])
        print("CATALOG_AX_ORDER",largeText,app.debugDescription)
        try catalogAudit(app,"ready");shot(largeText ? "catalog-ax-large":"catalog-ax-ready")
        app.buttons["IrodoriCatalogBatchSelect"].tap();let select=app.buttons["IrodoriCatalogSelect-ax-other"]
        for _ in 0..<8 {
            let frame=select.frame,window=app.windows.firstMatch.frame
            if select.isHittable && frame.midY > window.minY+100 && frame.midY < window.maxY-140 {break}
            if frame.midY < window.minY+100 {app.swipeDown()} else {app.swipeUp()}
        }
        print("CATALOG_AX_SELECTION_TARGET",select.frame,app.windows.firstMatch.frame)
        XCTAssertFalse(select.isSelected);select.tap();expectation(for:NSPredicate(format:"selected == true"),evaluatedWith:select);waitForExpectations(timeout:3)
        try catalogAudit(app,"selected");shot("catalog-ax-selected")
        let end=app.buttons["IrodoriCatalogBatchSelect"]
        if end.exists {end.tap()} else {
            // The standard narrow-width navigation bar moves both selection actions into More.
            let more=app.buttons["さらに表示"];XCTAssertTrue(more.exists);more.tap()
            let finish=app.buttons["選択を終了"];XCTAssertTrue(finish.waitForExistence(timeout:3));XCTAssertTrue(finish.isEnabled);finish.tap()
        }
        for _ in 0..<10{if preview.isHittable{break};app.swipeDown()};preview.tap()
        XCTAssertEqual(preview.label,"試聴を停止 あ・未追加の声")
        let otherPreview=app.buttons["IrodoriCatalogPreview-ax-added"]
        for _ in 0..<8 {if otherPreview.exists{break};app.swipeUp()}
        XCTAssertTrue(otherPreview.exists);XCTAssertFalse(otherPreview.isEnabled)
        for _ in 0..<10 {if preview.isHittable{break};app.swipeDown()}
        XCTAssertEqual(preview.value as? String,"試聴音声を取得中")
        print("CATALOG_AX_BUSY",app.debugDescription);try catalogAudit(app,"preview-preparing");shot("catalog-ax-preview-preparing")
        preview.tap();XCTAssertEqual(preview.label,"試聴 あ・未追加の声")
        let get=app.buttons["IrodoriCatalogImport-ax-new"];get.tap();XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout:3));app.alerts.firstMatch.buttons["取り込む"].tap()
        expectation(for:NSPredicate(format:"label BEGINSWITH %@","キャンセル"),evaluatedWith:get);waitForExpectations(timeout:5)
        XCTAssertFalse(preview.isEnabled)
        let progressValue=get.value as? String ?? ""
        XCTAssertTrue(progressValue.contains("取得の進捗"));XCTAssertTrue(progressValue.contains("%") || progressValue.contains("％"))
        print("CATALOG_AX_IMPORT",app.debugDescription);try catalogAudit(app,"import-preparing");shot("catalog-ax-import-preparing")
        // The large-text batch footer reduces the list viewport. Scroll the row's
        // cancel action above it rather than tapping its occluded snapshot frame.
        let footer=app.staticTexts["IrodoriCatalogBatchProgress"]
        for _ in 0..<6 {
            if !footer.exists || get.frame.maxY < footer.frame.minY-4 {break}
            let window=app.windows.firstMatch.frame
            let start=app.coordinate(withNormalizedOffset:.zero).withOffset(CGVector(dx:window.midX,dy:footer.frame.minY-20))
            let end=app.coordinate(withNormalizedOffset:.zero).withOffset(CGVector(dx:window.midX,dy:100))
            start.press(forDuration:0.01,thenDragTo:end)
        }
        XCTAssertTrue(get.isHittable);get.tap()
        expectation(for:NSPredicate(format:"enabled == true"),evaluatedWith:preview);waitForExpectations(timeout:3)
        app.terminate()
    }
    func testCatalogAccessibilityStatesAndAudit()throws {try auditCatalogStates(largeText:false)}
    func testCatalogAccessibilityLargeTextStatesAndAudit()throws {try auditCatalogStates(largeText:true)}
}


extension AIInferenceUITests {
    func testPeopleEvidenceMismatchShowsNoCandidatesWithoutFailureModal() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingFailureEvidence"]);send(app)
        let empty=app.staticTexts["AIAnalysisNoPeople"]
        reveal(app,empty);XCTAssertTrue(empty.waitForExistence(timeout:10))
        XCTAssertFalse(app.staticTexts["AIAnalysisFailureTitle"].exists)
        XCTAssertFalse(app.buttons["AIAnalysisFailureInlineDiagnostics"].exists)
    }
    func testDialogueFormatFailureModalCanCloseAndReopenWithoutSending() {
        let app=launch(["-AIAnalysisTestingFailureFormat"]);send(app)
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureTitle"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureTitle"].label.contains("回答形式"))
        app.buttons["AIAnalysisFailureClose"].tap()
        let reopen=app.buttons["AIAnalysisFailureReopen"];reveal(app,reopen);XCTAssertTrue(reopen.exists);reopen.tap()
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureTitle"].waitForExistence(timeout:3))
        XCTAssertFalse(app.otherElements["AIAnalysisWaiting"].exists)
    }
    func testQuotaFailureModalShowsResetOnlyWhenKnown() {
        let app=launch(["-AIAnalysisTestingFailureQuota","-AIAnalysisTestingResetDate"]);send(app)
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureTitle"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureTitle"].label.contains("利用上限"))
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureResetDate"].exists)
        XCTAssertFalse(app.staticTexts["AIAnalysisFailureResetUnknown"].exists)
    }
    func testInlinePolicyKeepsFailureDataWithoutModal() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingFailureFormat","-AIAnalysisTestingInlineFailures"]);send(app)
        let diagnostics=app.buttons["AIAnalysisFailureInlineDiagnostics"]
        // List rows below the long failure text are virtualized until scrolled into view.
        reveal(app,diagnostics)
        XCTAssertTrue(diagnostics.waitForExistence(timeout:3))
        XCTAssertFalse(app.staticTexts["AIAnalysisFailureTitle"].exists)
        XCTAssertFalse(app.otherElements["AIAnalysisWaiting"].exists)
        reveal(app,diagnostics);diagnostics.tap()
        XCTAssertTrue(app.buttons["AIResponseLogCopy"].waitForExistence(timeout:3))
    }
}


extension AIConnectionSettingsUITests {
    func testPCCIneligibleDeviceHidesOnlyAddChoice() {
        let app=launch(["-AIConnectionTestingPCCIneligible"])
        XCTAssertFalse(app.buttons["AIPCCAdd"].exists)
        XCTAssertTrue(app.buttons["AIConnectionAdd"].label.contains("有料サブスクリプションが必要"))
        XCTAssertEqual(app.buttons["AICompatibleAdd"].label,"互換APIの接続先を追加")
    }
    func testPCCRegistrationDisablesAddAndDeleteReenablesIt() {
        let app=launch(["-AIConnectionTestingPCCEligible"])
        let addPCC=app.buttons["AIPCCAdd"]
        XCTAssertTrue(addPCC.isEnabled);addPCC.tap();XCTAssertFalse(addPCC.isEnabled)
        let row=app.cells.containing(.staticText,identifier:"Apple Private Cloud Compute").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:3));row.swipeLeft()
        app.buttons["AIPCCDelete"].tap()
        let confirm=app.alerts["PCCの接続設定を削除しますか？"]
        XCTAssertTrue(confirm.waitForExistence(timeout:3));confirm.buttons["削除"].tap()
        XCTAssertTrue(addPCC.isEnabled);XCTAssertFalse(row.exists)
        addPCC.tap();XCTAssertFalse(addPCC.isEnabled)
    }
    func testConnectionAddLabelsWrapAtAccessibilityTextSize() {
        let app=launch(["-AIConnectionTestingPCCIneligible","-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"])
        let paid=app.buttons["AIConnectionAdd"]
        XCTAssertTrue(paid.label.contains("有料サブスクリプションが必要"));XCTAssertTrue(paid.isHittable)
        let compatible=app.buttons["AICompatibleAdd"]
        if !compatible.isHittable{app.swipeUp()}
        XCTAssertEqual(compatible.label,"互換APIの接続先を追加");XCTAssertTrue(compatible.isHittable)
        let attachment=XCTAttachment(screenshot:app.screenshot());attachment.name="AI-connection-labels-AX-XXXL";attachment.lifetime = .keepAlways;add(attachment)
    }
}


extension AIInferenceUITests {
    func testFailureSourceActionReturnsAfterModalDismissal() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingFailureSafety","-AIAnalysisTestingNavigation"]);send(app)
        XCTAssertTrue(app.staticTexts["AIAnalysisFailureTitle"].waitForExistence(timeout:10))
        app.buttons["AIAnalysisFailureSource"].tap()
        XCTAssertTrue(app.navigationBars["人物・声"].waitForExistence(timeout:5))
        XCTAssertFalse(app.staticTexts["AIAnalysisFailureTitle"].exists)
    }
}
extension AIConnectionSettingsUITests {
    func testConnectionAddLabelsAreLocalizedInEnglish() {
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-AIConnectionTesting","-AIConnectionTestingPCCIneligible","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["AIConnectionAdd"].waitForExistence(timeout:20))
        XCTAssertEqual(app.buttons["AIConnectionAdd"].label,"Connect to ChatGPT (paid subscription required)")
        XCTAssertEqual(app.buttons["AICompatibleAdd"].label,"Add a compatible API connection")
    }
}

final class DialogueRuleAndRecordingUITests: XCTestCase {
    private func screenshot(_ name:String) {
        let shot=XCTAttachment(screenshot:XCUIScreen.main.screenshot());shot.name=name;shot.lifetime = .keepAlways;add(shot)
    }
    private func openRuleFromPeople(_ app:XCUIApplication) {
        XCTAssertFalse(app.navigationBars.buttons["ManualDialogueRule"].exists)
        let people=app.navigationBars.buttons["ManualDialoguePeople"]
        XCTAssertTrue(people.waitForExistence(timeout:5));XCTAssertTrue(people.isHittable);people.tap()
        let rule=app.cells["ManualDialogueRule"]
        for _ in 0..<8 {if rule.isHittable {break};app.swipeUp()}
        XCTAssertTrue(rule.isHittable);screenshot("dialogue-rule-settings-entry");rule.tap()
    }
    func testUncertainRuleRequiresConfirmationAndCanBeChangedLater() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-DialogueRuleTestingChoose","-AppleLanguages","(en)","-AppleLocale","en_JP"]
        app.launch()
        let picker=app.tables["DialogueRulePicker"],save=app.buttons["DialogueRuleSave"]
        XCTAssertTrue(picker.waitForExistence(timeout:20));XCTAssertFalse(save.isEnabled)
        screenshot("dialogue-rule-initial-en")
        app.navigationBars.buttons["Cancel"].tap()
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled)
        openRuleFromPeople(app)
        XCTAssertTrue(picker.waitForExistence(timeout:5));XCTAssertFalse(save.isEnabled)
        picker.cells["DialogueRule-doubleQuotes"].tap();XCTAssertTrue(save.isEnabled);save.tap()
        app.navigationBars.buttons.element(boundBy:0).tap() // People -> dialogue editor.
        XCTAssertFalse(app.buttons["ManualDialogueCandidate-0"].exists)
        openRuleFromPeople(app)
        picker.cells["DialogueRule-japanese"].tap();screenshot("dialogue-rule-change-en");save.tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:5))
    }
    func testPeopleAndAIRemainDirectlyAvailableInPortrait() {
        continueAfterFailure=false;XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialoguePeople"].waitForExistence(timeout:20))
        XCTAssertTrue(app.navigationBars.buttons["ManualDialoguePeople"].isHittable)
        XCTAssertTrue(app.navigationBars.buttons["ManualDialogueAI"].isHittable)
        XCTAssertFalse(app.navigationBars.buttons["ManualDialogueRule"].exists)
        screenshot("dialogue-two-navigation-actions-portrait")
        openRuleFromPeople(app)
        XCTAssertTrue(app.tables["DialogueRulePicker"].waitForExistence(timeout:5))
        screenshot("dialogue-rule-from-novel-settings-ja")
    }
    func testLocalRecordingSwitchesNeedNoConfirmationForCompatibleAndPCC() {
        continueAfterFailure=false
        for language in ["ja","en"] {for pcc in [false,true] {
            let app=XCUIApplication()
            app.launchArguments=["-ManualDialogueUITesting","-AIConnectionTesting","-AppleLanguages","("+language+")","-AppleLocale","en_JP",pcc ? "-AIConnectionTestingPCCEligible" : "-AIConnectionTestingCompatible"]
            app.launch()
            XCTAssertTrue(app.buttons["AIConnectionAdd"].waitForExistence(timeout:20))
            if pcc {app.buttons["AIPCCAdd"].tap()}
            let row=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","AIConnection-")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout:5));row.tap()
            let toggle=app.switches["AIResponseRecording"]
            for _ in 0..<12 {if toggle.isHittable {break};app.swipeUp()}
            XCTAssertTrue(toggle.isHittable);XCTAssertEqual(toggle.value as? String,"0")
            let successes=app.switches["AIResponseRecordingSuccess"]
            XCTAssertEqual(successes.value as? String,"0");XCTAssertFalse(successes.isEnabled)
            if toggle.switches.firstMatch.exists {toggle.switches.firstMatch.tap()} else {toggle.tap()}
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertTrue(app.staticTexts["AIResponseRecordingHelp"].exists)
            XCTAssertEqual(toggle.value as? String,"1")
            XCTAssertTrue(successes.isEnabled)
            if successes.switches.firstMatch.exists {successes.switches.firstMatch.tap()} else {successes.tap()}
            XCTAssertEqual(successes.value as? String,"1")
            screenshot((pcc ? "local-recording-pcc-":"local-recording-compatible-")+language)
            if toggle.switches.firstMatch.exists {toggle.switches.firstMatch.tap()} else {toggle.tap()};XCTAssertEqual(toggle.value as? String,"0")
            XCTAssertFalse(successes.isEnabled);XCTAssertEqual(successes.value as? String,"1")
            app.terminate()
        }}
    }
}

extension DialogueRuleAndRecordingUITests {
    func testRecordedSyntheticResponseCanBeViewedLaterInConnectionLogs() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-AIConnectionTesting","-AIConnectionTestingCompatible","-AIConnectionTestingRecordedResponse","-AppleLanguages","(en)","-AppleLocale","en_JP"]
        app.launch()
        let row=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","AIConnection-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:20));row.tap()
        let logLink=app.buttons["AI request diagnostic logs"]
        for _ in 0..<12 {if logLink.isHittable{break};app.swipeUp()}
        XCTAssertTrue(logLink.isHittable);logLink.tap()
        let record=app.staticTexts["AIResponseLogReason-evidence-filtered"].firstMatch
        for _ in 0..<8 {if record.isHittable{break};app.swipeUp()}
        XCTAssertTrue(record.waitForExistence(timeout:5));record.tap()
        let response=app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","RAW_RESPONSE_ONLY_MARKER")).firstMatch
        XCTAssertTrue(response.waitForExistence(timeout:5))
        let attachment=XCTAttachment(screenshot:app.screenshot());attachment.name="response-recorded-private-store-en";attachment.lifetime = .keepAlways;add(attachment)
        app.navigationBars.buttons.element(boundBy:0).tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        let allLogs=app.buttons["AIResponseAllLogs"]
        XCTAssertTrue(allLogs.waitForExistence(timeout:5));allLogs.tap()
        XCTAssertTrue(app.navigationBars["AI request diagnostic logs"].waitForExistence(timeout:5))

    }
}

extension DialogueRuleAndRecordingUITests {
    func testPendingDialogueRuleDoesNotBlockCharacterExtractionSettings() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-DialogueRuleTestingChoose","-AppleLanguages","(en)","-AppleLocale","en_JP"]
        app.launch()
        XCTAssertTrue(app.tables["DialogueRulePicker"].waitForExistence(timeout:20))
        app.navigationBars.buttons["Cancel"].tap()
        app.buttons["ManualDialoguePeople"].tap();app.buttons["ManualPeopleAI"].tap()
        XCTAssertTrue(app.staticTexts["AIAnalysisScope"].waitForExistence(timeout:5))
        XCTAssertFalse(app.tables["DialogueRulePicker"].exists)
    }
}


extension DialogueRuleAndRecordingUITests {
    func testSuccessfulSyntheticResponseIsLabeledAndCanBeViewed() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-AIConnectionTesting","-AIConnectionTestingCompatible","-AIConnectionTestingRecordedSuccess","-AppleLanguages","(en)","-AppleLocale","en_JP"]
        app.launch()
        let row=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","AIConnection-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:20));row.tap()
        let logs=app.buttons["AI request diagnostic logs"]
        for _ in 0..<12 {if logs.isHittable {break};app.swipeUp()}
        XCTAssertTrue(logs.isHittable);logs.tap()
        let record=app.staticTexts["AIResponseLogReason-success"].firstMatch
        for _ in 0..<8 {if record.isHittable {break};app.swipeUp()}
        XCTAssertTrue(record.waitForExistence(timeout:5));XCTAssertTrue(record.label.contains("Successful response"));record.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","SUCCESS_RESPONSE_ONLY_MARKER")).firstMatch.waitForExistence(timeout:5))
        let shot=XCTAttachment(screenshot:app.screenshot());shot.name="successful-response-diagnostic-en";shot.lifetime = .keepAlways;add(shot)
    }
}


extension DialogueRuleAndRecordingUITests {
    func testPCCSentInstructionsInputAndVoiceIDsAppearWithTheResponse() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-AIConnectionTesting","-AIConnectionTestingPCCEligible","-AIConnectionTestingRecordedPCCRequest","-AppleLanguages","(en)","-AppleLocale","en_JP"]
        app.launch()
        let row=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","AIConnection-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:20));row.tap()
        let logs=app.buttons["AI request diagnostic logs"]
        for _ in 0..<12 {if logs.isHittable {break};app.swipeUp()}
        XCTAssertTrue(logs.isHittable);logs.tap()
        let record=app.staticTexts["AIResponseLogReason-voice-candidate-id"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout:5));record.tap()
        let detail=app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","SYNTHETIC_SENT_INSTRUCTIONS")).firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout:5))
        for marker in ["SYNTHETIC_SENT_TEXT","SYNTHETIC_RECEIVED_RESPONSE","v-0123456789abcdef01234567","Application request passed to PCC"] {XCTAssertTrue(detail.label.contains(marker))}
        app.swipeUp()
        let shot=XCTAttachment(screenshot:app.screenshot());shot.name="pcc-request-and-response-en";shot.lifetime = .keepAlways;add(shot)
    }
}

final class AIConnectionUIKitNavigationUITests:XCTestCase {
    func testPeopleConnectionSettingsPreservesActualMainTabsAcrossReopening() {
        checkMainTabs(language:"ja")
    }
    func testEnglishPeopleAndNormalSettingsNavigationPreserveActualMainTabs() {
        checkMainTabs(language:"en")
    }
    private func checkMainTabs(language:String) {
        continueAfterFailure=false
        let english=language == "en"
        let titles=english ? ["Bookshelf","Search","Web import","Settings"] : ["本棚","Web検索","Web取込","設定"]
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueUITestingMainTabs","-AppleLanguages","(\(language))","-AppleLocale","\(language)_JP"]
        app.launch()
        let novel=app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH %@","手動割り当て検証")).firstMatch
        XCTAssertTrue(novel.waitForExistence(timeout:30));novel.tap()
        let detail=app.buttons[english ? "Detail" : "詳細"].firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout:8));detail.tap()
        let entry=app.cells["ManualDialogueEntry"]
        for _ in 0..<10 {if entry.isHittable {break};app.swipeUp()}
        XCTAssertTrue(entry.isHittable)
        XCTAssertTrue(entry.staticTexts[english ? "Assign characters to dialogue" : "人物・セリフの手動割り当て"].exists)
        entry.tap()
        var people=app.buttons["ManualDialoguePeople"]
        if !people.waitForExistence(timeout:3) {
            let overflow=app.buttons["OverflowBarButtonItem"]
            XCTAssertTrue(overflow.waitForExistence(timeout:5));overflow.tap()
            people=app.buttons[english ? "Characters and voices" : "人物・声"]
        }
        XCTAssertTrue(people.waitForExistence(timeout:5));people.tap();app.buttons["ManualPeopleAI"].tap()
        let settings=app.buttons["AIBatchConnectionSettings"]
        for _ in 0..<10 {if settings.isHittable {break};app.swipeUp()}
        XCTAssertTrue(settings.isHittable);XCTAssertEqual(settings.label,english ? "AI connection settings" : "AIの接続設定")
        for _ in 0..<2 {
            settings.tap()
            XCTAssertTrue(app.buttons["AIResponseAllLogs"].waitForExistence(timeout:8))
            for title in titles {XCTAssertTrue(app.buttons[title].firstMatch.exists,title)}
            let shot=XCTAttachment(screenshot:app.screenshot());shot.name="people-connections-main-tabs-\(language)";shot.lifetime = .keepAlways;add(shot)
            app.navigationBars.buttons.matching(identifier:"BackButton").firstMatch.tap()
            XCTAssertTrue(settings.waitForExistence(timeout:8))
            XCTAssertTrue(app.buttons[titles[0]].firstMatch.exists)
        }
        app.buttons[titles[3]].firstMatch.tap()
        let normalSettings=app.staticTexts[english ? "AI connections" : "AIの接続設定"].firstMatch
        for _ in 0..<25 {if normalSettings.isHittable {break};app.swipeUp()}
        XCTAssertTrue(normalSettings.isHittable);normalSettings.tap()
        XCTAssertTrue(app.buttons["AIResponseAllLogs"].waitForExistence(timeout:8))
        for title in titles {XCTAssertTrue(app.buttons[title].firstMatch.exists,title)}
    }
}

final class TabSafeProductNavigationUITests:XCTestCase {
    private func launch(_ extra:[String]=[],english:Bool=false)->XCUIApplication {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueUITestingMainTabs","-AppleLanguages",english ? "(en)":"(ja)","-AppleLocale",english ? "en_JP":"ja_JP"]+extra;app.launch();return app
    }
    private func checkTabs(_ app:XCUIApplication,english:Bool=false) {
        for title in english ? ["Bookshelf","Search","Web import","Settings"]:["本棚","Web検索","Web取込","設定"] {XCTAssertTrue(app.buttons[title].firstMatch.exists,title)}
    }
    private func back(_ app:XCUIApplication) {app.navigationBars.buttons.matching(identifier:"BackButton").firstMatch.tap()}
    func testNovelDetailAuthorUsesOrdinaryBookshelfSearch() {
        let app = launch(["-TabNavigationTestingImport", "-TabNavigationTestingAuthorSearch"])
        func novel(_ title: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
        let source = novel("Navigation Test Novel")
        let control = novel("Unrelated Control Novel")
        XCTAssertTrue(source.waitForExistence(timeout: 30))
        XCTAssertTrue(control.exists)
        source.tap()
        let detail = app.buttons["詳細"].firstMatch
        if !detail.waitForExistence(timeout: 3) {
            let more = app.buttons["OverflowBarButtonItem"].firstMatch
            XCTAssertTrue(more.waitForExistence(timeout: 5))
            more.tap()
        }
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        detail.tap()
        let author = app.staticTexts["AuthorFixture"].firstMatch
        XCTAssertTrue(author.waitForExistence(timeout: 8))
        author.tap()
        let search = app.buttons["本棚で著者名を検索する"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()

        let authorMatch = novel("Author Match Novel")
        let titleMatch = novel("AuthorFixture Title Match")
        XCTAssertTrue(control.waitForNonExistence(timeout: 8))
        XCTAssertTrue(authorMatch.exists)
        XCTAssertTrue(titleMatch.exists)
        XCTAssertTrue(source.exists)
        XCTAssertFalse(app.navigationBars["小説の詳細"].exists)
        checkTabs(app)
    }
    func testNovelImportLinkPreservesActualBookTabAcrossChangesAndReentryJapanese() {checkImport(english:false)}
    func testNovelImportLinkPreservesActualBookTabAcrossChangesAndReentryEnglish() {checkImport(english:true)}
    func testNovelImportClosesStaleScreensWhenAnotherTabChangesRealm() {
        checkImport(english:false, realmChange:true)
    }
    private func checkImport(english:Bool, realmChange:Bool=false) {
        let app=launch(["-TabNavigationTestingImport"] + (realmChange ? ["-TabNavigationTestingImportRealmChange"] : []),english:english)
        checkTabs(app,english:english)
        let novel=app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH %@","Navigation Test Novel")).firstMatch
        XCTAssertTrue(novel.waitForExistence(timeout:30));novel.tap()
        let detail=app.buttons[english ? "Detail":"詳細"].firstMatch
        if !detail.waitForExistence(timeout:3) {
            let more=app.buttons["OverflowBarButtonItem"].firstMatch
            XCTAssertTrue(more.waitForExistence(timeout:5));more.tap()
        }
        XCTAssertTrue(detail.waitForExistence(timeout:5));detail.tap()
        let entry=app.staticTexts[english ? "Specify the portions to import for this novel":"この小説の取込対象を指定する"].firstMatch
        for _ in 0..<15 {if entry.isHittable {break};app.swipeUp()}
        XCTAssertTrue(entry.isHittable);entry.tap()
        let site=app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@","Navigation Site")).firstMatch
        for _ in 0..<2 {
            XCTAssertTrue(site.waitForExistence(timeout:8));site.tap()
            let body=app.buttons[english ? "Body":"本文"].firstMatch
            XCTAssertTrue(body.waitForExistence(timeout:8));body.tap();checkTabs(app,english:english)
            back(app)
        }
        back(app);XCTAssertTrue(entry.waitForExistence(timeout:8));entry.tap()
        XCTAssertTrue(site.waitForExistence(timeout:8));site.tap();checkTabs(app,english:english)
        let shot=XCTAttachment(screenshot:app.screenshot());shot.name="tab-safe-import-\(english ? "en":"ja")";shot.lifetime = .keepAlways;add(shot)
        if realmChange {
            app.buttons["設定"].firstMatch.tap()
            let change = app.buttons["TabNavigationTestRealmChange"]
            XCTAssertTrue(change.waitForExistence(timeout: 8)); change.tap()
            app.buttons["本棚"].firstMatch.tap()
            XCTAssertTrue(entry.waitForExistence(timeout: 8))
            XCTAssertFalse(site.exists)
            XCTAssertFalse(app.buttons["本文"].exists)
            entry.tap()
            XCTAssertTrue(site.waitForExistence(timeout: 8))
            site.tap()
            XCTAssertTrue(app.buttons["本文"].waitForExistence(timeout: 8))
            checkTabs(app)
        }
    }
    func testNestedAISettingsDetailsLogsAndIndependentSetupSheet() {
        let app=launch(["-TabNavigationTestingLogs"])
        app.buttons["設定"].firstMatch.tap()
        let entry=app.staticTexts["AIの接続設定"].firstMatch
        for _ in 0..<25 {if entry.isHittable {break};app.swipeUp()}
        XCTAssertTrue(entry.isHittable);entry.tap()
        // The compatible setup has its own NavigationStack and must still dismiss normally.
        let compatible=app.buttons["AICompatibleAdd"];XCTAssertTrue(compatible.waitForExistence(timeout:8));compatible.tap()
        let cancel=app.buttons["キャンセル"].firstMatch;XCTAssertTrue(cancel.waitForExistence(timeout:5));cancel.tap()
        XCTAssertTrue(compatible.waitForExistence(timeout:5));checkTabs(app)
        app.buttons["AIConnectionAdd"].tap()
        let connection=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","AIConnection-")).firstMatch
        XCTAssertTrue(connection.waitForExistence(timeout:5));connection.tap()
        // Match the existing localized title without depending on scroll position.
        let localizedLogs=app.buttons.matching(NSPredicate(format:"label CONTAINS %@","診断ログ")).firstMatch
        for _ in 0..<12 {if localizedLogs.isHittable {break};app.swipeUp()}
        XCTAssertTrue(localizedLogs.isHittable);localizedLogs.tap();checkTabs(app)
        back(app);XCTAssertTrue(localizedLogs.waitForExistence(timeout:5));localizedLogs.tap();checkTabs(app);back(app);back(app)
        let all=app.buttons["AIResponseAllLogs"];XCTAssertTrue(all.waitForExistence(timeout:5));all.tap()
        let record=app.staticTexts["AIResponseLogReason-navigation-fixture"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout:5));record.tap();checkTabs(app)
        XCTAssertTrue(app.buttons["AIResponseLogCopy"].waitForExistence(timeout:5))
        back(app);XCTAssertTrue(record.waitForExistence(timeout:5));record.tap();checkTabs(app)
    }
    func testIrodoriSettingsLinksHostedInActualTabStack() {
        // Production Settings hides this entry when the simulator lacks Apple GPU family 7.
        // The fixture hosts the same view in the real storyboard's bookshelf navigation stack.
        let app=launch(["-TabNavigationTestingIrodori"])
        let models=app.buttons["IrodoriModelsEntry"];XCTAssertTrue(models.waitForExistence(timeout:8));models.tap();checkTabs(app);back(app)
        let management=app.buttons["IrodoriVoiceManagementEntry"];XCTAssertTrue(management.waitForExistence(timeout:8));management.tap();checkTabs(app)
        let catalog=app.buttons["IrodoriCatalogEntry"]
        XCTAssertTrue(catalog.waitForExistence(timeout:8));catalog.tap();checkTabs(app);back(app)
        XCTAssertTrue(catalog.waitForExistence(timeout:8));catalog.tap();checkTabs(app);back(app)
        app.buttons["IrodoriStartGeneration"].tap()
        let setup=app.buttons["IrodoriModelSetupLink"]
        XCTAssertTrue(setup.waitForExistence(timeout:8));setup.tap()
        XCTAssertTrue(app.buttons["IrodoriModelsEntry"].waitForExistence(timeout:8));back(app)
        app.buttons["閉じる"].firstMatch.tap()
        XCTAssertTrue(catalog.waitForExistence(timeout:8));checkTabs(app);back(app)
        let audio=app.buttons["事前生成音声の管理"].firstMatch
        for _ in 0..<8 {if audio.isHittable {break};app.swipeUp()}
        XCTAssertTrue(audio.isHittable);audio.tap();checkTabs(app);back(app)
        XCTAssertFalse(app.buttons["speech.cpp ライセンス"].exists)
    }

    func testRightsNotationIncludesIrodoriAndBundledRuntimeLicenses() {
        checkRightsNotation(english: false)
    }

    func testEnglishRightsNotationAtAccessibilityTextSize() {
        checkRightsNotation(english: true)
    }

    private func checkRightsNotation(english: Bool) {
        let app = launch(english ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [], english: english)
        app.buttons[english ? "Settings" : "設定"].firstMatch.tap()
        let settings = app.tables.firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 8), "Settings form did not open")
        let rights = settings.staticTexts[english ? "Copyrights" : "権利表記"].firstMatch
        for _ in 0..<30 {
            if rights.isHittable { break }
            // Start inside the form; a screen-wide gesture can start on the floating tab bar.
            let start = settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.74))
            let end = settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18))
            start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        }
        XCTAssertTrue(rights.isHittable, "Copyrights row was not reached")
        rights.tap()
        let text = app.textViews["RightsNotationText"]
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        let contents = text.value as? String ?? ""
        let iconHeading = english ? "------ NovelSpeaker Icon ------" : "------ NovelSpeaker アイコン ------"
        let irodoriHeading = english ? "Speech synthesis with Irodori-TTS" : "Irodori-TTSによる音声合成"
        XCTAssertTrue(contents.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(iconHeading))
        XCTAssertFalse(contents.contains("[[IRODORI_CREDITS]]"))
        for expected in [irodoriHeading, "Irodori-TTS (Aratako)", "https://github.com/nyosegawa/speech.cpp", "------- ggml -------", "The ggml authors", "SZTextView"] {
            XCTAssertTrue(contents.contains(expected), expected)
        }
        let cpuCredit = english ? "CPU runtime: irodori-cpu (Sakasegawa, modified for iOS)"
                                : "CPU版の実行エンジン: irodori-cpu (Sakasegawa、iOS向けに変更)"
        for expected in [cpuCredit, "https://github.com/nyosegawa/irodori-cpu", "------- irodori-cpu -------",
                         "Apache License", "Copyright 2026 Sakasegawa", "------- Unicode-15.0.0 -------",
                         "1991-2022 Unicode, Inc."] {
            XCTAssertTrue(contents.contains(expected), expected)
        }
        if english {
            for translated in ["Source material in the icon:", "Page Turn Sound 1", "Open JTalk Dictionary"] { XCTAssertTrue(contents.contains(translated), translated) }
            for untranslated in ["アイコン内素材", "本をめくる音", "Open JTalk 辞書"] { XCTAssertFalse(contents.contains(untranslated), untranslated) }
            XCTAssertTrue(app.navigationBars["Copyrights"].exists)
        }
        XCTAssertTrue(text.isHittable)
        text.swipeUp()
        XCTAssertTrue(text.isHittable)
    }
}

extension AIInferenceUITests {
    func testIndependentFailureSheetKeepsNestedDiagnosticsNavigation() {
        let app=launch(["-AIAnalysisTestingFailureFormat"]);send(app)
        let diagnostics=app.buttons["AIAnalysisFailureDiagnostics"]
        XCTAssertTrue(diagnostics.waitForExistence(timeout:10));diagnostics.tap()
        XCTAssertTrue(app.buttons["AIResponseLogCopy"].waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["AIAnalysisFailureSavedLogs"].exists)
        app.navigationBars.buttons.element(boundBy:0).tap()
        let close=app.buttons["AIAnalysisFailureClose"]
        XCTAssertTrue(close.waitForExistence(timeout:5));close.tap()
        XCTAssertFalse(app.staticTexts["AIAnalysisFailureTitle"].exists)
    }
}

extension AIInferenceUITests {
    func testEmptyVoiceReasonsShowUnknownAndRealVoiceAttributes() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople","-AIAnalysisTestingVoiceRecommendations","-AIAnalysisTestingEmptyVoiceReason"]);send(app)
        let reason=app.staticTexts["AIPersonVoiceReason-0-p0"];reveal(app,reason)
        XCTAssertTrue(reason.waitForExistence(timeout:8));XCTAssertTrue(reason.label.contains("不明"))
        let attributes=app.staticTexts["AIPersonVoiceAttributes-0-p0"]
        XCTAssertTrue(attributes.waitForExistence(timeout:5));XCTAssertTrue(attributes.label.contains("落ち着いた声"))
    }
}
final class ExactFailureLogUITests:XCTestCase {
    private func check(_ extra:[String],english:Bool,available:Bool) {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueUITestingMainTabs","-AIFailureExactLogTesting","-AppleLanguages",english ? "(en)":"(ja)","-AppleLocale",english ? "en_JP":"ja_JP"]+extra;app.launch()
        let entry=app.buttons["ExactFailureLogEntry"];XCTAssertTrue(entry.waitForExistence(timeout:20));entry.tap()
        if available {
            XCTAssertTrue(app.buttons["AIResponseLogCopy"].waitForExistence(timeout:8))
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","EXPECTED_DIAGNOSTIC_MARKER")).firstMatch.exists)
        } else {XCTAssertTrue(app.staticTexts["AIAnalysisFailureLogUnavailable"].waitForExistence(timeout:8));XCTAssertFalse(app.buttons["AIResponseLogCopy"].exists)}
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","UNRELATED_DIAGNOSTIC_MARKER")).firstMatch.exists)
        XCTAssertFalse(app.buttons["AIAnalysisFailureSavedLogs"].exists)
        for title in english ? ["Bookshelf","Search","Web import","Settings"]:["本棚","Web検索","Web取込","設定"] {XCTAssertTrue(app.buttons[title].firstMatch.exists)}
        app.navigationBars.buttons.matching(identifier:"BackButton").firstMatch.tap();XCTAssertTrue(entry.waitForExistence(timeout:5));entry.tap()
        XCTAssertTrue((available ? app.buttons["AIResponseLogCopy"]:app.staticTexts["AIAnalysisFailureLogUnavailable"]).waitForExistence(timeout:5))
    }
    func testSavedLogDoesNotOpenNewerUnrelatedRecordJapanese() {check([],english:false,available:true)}
    func testSavedLogDoesNotOpenNewerUnrelatedRecordEnglish() {check([],english:true,available:true)}
    func testUnsavedRequestDoesNotOpenUnrelatedRecordEnglish() {check(["-AIFailureUnsavedLogTesting"],english:true,available:false)}
    func testDeletedLogDoesNotOpenUnrelatedRecordJapanese() {check(["-AIFailureDeletedLogTesting"],english:false,available:false)}
}

extension AIInferenceUITests {
    func testEmptyVoiceReasonsAreUnknownInEnglishWithoutTranslatingAttributes() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-AIAnalysisTesting","-AIAnalysisTestingPeople","-AIAnalysisTestingMultiplePeople","-AIAnalysisTestingVoiceRecommendations","-AIAnalysisTestingEmptyVoiceReason","-AppleLanguages","(en)","-AppleLocale","en_US"];app.launch()
        XCTAssertTrue(app.staticTexts["AIAnalysisScope"].waitForExistence(timeout:20))
        let start=app.buttons["AIAnalysisStart"];reveal(app,start);start.tap()
        XCTAssertTrue(app.alerts.buttons["Send and analyze"].waitForExistence(timeout:5));app.alerts.buttons["Send and analyze"].tap()
        let reason=app.staticTexts["AIPersonVoiceReason-0-p0"];reveal(app,reason)
        XCTAssertTrue(reason.waitForExistence(timeout:8));XCTAssertTrue(reason.label.contains("Unknown"))
        let attributes=app.staticTexts["AIPersonVoiceAttributes-0-p0"]
        XCTAssertTrue(attributes.waitForExistence(timeout:5));XCTAssertTrue(attributes.label.contains("Voice attributes:"));XCTAssertTrue(attributes.label.contains("落ち着いた声"))
    }
}

extension AIInferenceUITests {
    func testExistingUnassignedCharacterDoesNotShowUnusedRecommendationAttributes() {
        let app=launch(["-AIAnalysisTestingPeople","-AIAnalysisTestingAliases","-AIAnalysisTestingVoiceRecommendations","-AIAnalysisTestingEmptyVoiceReason","-AIAnalysisTestingExistingVoiceUnset"]);send(app)
        let action=app.buttons["AIPersonAction-0-p0"];reveal(app,action);action.tap()
        app.buttons["既存人物の別名として登録…"].tap()
        let target=app.buttons["AIAliasTarget-p-a"];XCTAssertTrue(target.waitForExistence(timeout:5));target.tap()
        let reason=app.staticTexts["AIPersonVoiceReason-0-p0"];reveal(app,reason)
        XCTAssertTrue(reason.waitForExistence(timeout:8));XCTAssertTrue(reason.label.contains("不明"))
        XCTAssertFalse(app.staticTexts["AIPersonVoiceAttributes-0-p0"].exists)
        XCTAssertFalse(app.buttons["AIPersonChooseVoice-0-p0"].exists)
    }
}


final class IntegratedDialogueUITests:XCTestCase {
    private func revealArtwork(_ app: XCUIApplication, id: Int) -> XCUIElement {
        let button = app.buttons["DialogueAvatarArtwork-\(id)"]
        let list = app.scrollViews["DialogueAvatarArtworkList"]
        let header = app.navigationBars["絵柄を選ぶ"]
        for defaultDown in [false,true] {
            for _ in 0..<12 {
                let frame = list.frame
                let top = max(frame.minY,header.exists ? header.frame.maxY : frame.minY) + 8
                let bottom = frame.maxY - 8
                let exists = button.exists
                let y = exists ? button.frame.midY : 0
                // A partially visible tile can be reported hittable while
                // its center lies under the translucent navigation bar.
                if exists && button.isHittable && y >= top && y <= bottom { return button }
                let down = exists ? y < top : defaultDown
                let from = list.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:down ? 0.30 : 0.78))
                let to = list.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:down ? 0.78 : 0.30))
                from.press(forDuration:0.1,thenDragTo:to)
            }
        }
        XCTAssertTrue(button.exists && button.isHittable, "Artwork \(id) is reachable")
        return button
    }
    private func artworkID(_ choose: XCUIElement) throws -> Int {
        let value = try XCTUnwrap(choose.value as? String)
        return try XCTUnwrap(Int(String(value.reversed().prefix(while: { $0.isNumber }).reversed())))
    }
    private func waitForArtworkSelection(_ app: XCUIApplication, choose: XCUIElement, id: Int) {
        // The parent may exist below the full-screen cover during its closing
        // animation. Do not inspect its draft until the cover has gone.
        XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:8))
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        let condition = NSPredicate { _,_ in
            guard let value=choose.value as? String else { return false }
            return Int(String(value.reversed().prefix(while:{$0.isNumber}).reversed())) == id
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:condition,object:choose)],timeout:5),.completed)
    }

    func testIntegratedPaletteSurvivesRenameReassignmentAndConfirmation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueIntegratedPalette", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let first = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        func geometry() throws -> [String: Any] {
            let value = try XCTUnwrap(app.otherElements["ManualDialogueGeometry"].value as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
        }
        func colors() throws -> [[String: Any]] { try XCTUnwrap(try geometry()["colors"] as? [[String: Any]]) }
        first.tap()
        app.buttons["別の人物を採用する"].tap()
        let before = try colors()
        XCTAssertNotEqual(before[0]["slot"] as? Int, before[1]["slot"] as? Int)
        XCTAssertNotEqual(before[0]["fill"] as? String, before[1]["fill"] as? String)
        for color in before { XCTAssertGreaterThanOrEqual(color["contrast"] as? Double ?? 0, 4.5) }
        app.buttons["人物・声"].tap()
        app.cells.containing(.staticText, identifier: "別の人物").buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ManualPersonRename-")).firstMatch.tap()
        let field = app.textFields["ManualCharacterName"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap(); field.typeKey("a", modifierFlags: .command); field.typeText("Renamed Character")
        app.buttons["ManualCharacterSave"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("Renamed Character"))
        let renamed = try colors()
        XCTAssertEqual(renamed[0]["fill"] as? String, before[0]["fill"] as? String)
        XCTAssertEqual(renamed[1]["fill"] as? String, before[1]["fill"] as? String)
        app.buttons["ManualDialogueConfirmAI"].tap()
        let confirmed = try colors()
        XCTAssertEqual(confirmed[0]["fill"] as? String, before[0]["fill"] as? String)
        XCTAssertEqual(confirmed[1]["fill"] as? String, before[1]["fill"] as? String)
        first.tap()
        app.buttons["ManualDialogueAssign"].tap()
        app.buttons["候補の長い人物名を表示する検証用の人物"].tap()
        let reassigned = try colors()
        XCTAssertEqual(reassigned[0]["fill"] as? String, before[1]["fill"] as? String)
        XCTAssertEqual(reassigned[1]["fill"] as? String, before[1]["fill"] as? String)
    }

    func testWithheldRawConflictTogglesSelectionWithoutOfferingAdoption() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueIntegratedRawConflict", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let line = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(line.waitForExistence(timeout: 20))
        XCTAssertTrue(line.label.contains("保留"))
        line.tap()
        XCTAssertTrue(line.label.contains("選択中"))
        XCTAssertFalse(app.buttons["別の人物を採用する"].exists)
        line.tap()
        XCTAssertTrue(line.label.contains("未選択"))
        line.tap()
        app.buttons["ManualDialogueAssign"].tap()
        app.buttons["通常会話音声（明示指定）"].tap()
        XCTAssertFalse(line.label.contains("保留"))
        XCTAssertTrue(line.label.contains("通常会話音声"))
    }

    func testManualOverrideAndBulkConfirmationAreSeparateFromTheDraft() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let confirm=app.buttons["ManualDialogueConfirmAI"]
        XCTAssertTrue(confirm.waitForExistence(timeout:20))
        XCTAssertTrue(confirm.label.contains("2"))
        let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.label.contains("AI候補"))
        XCTAssertTrue(first.label.contains("候補が分かれています"))
        XCTAssertTrue(first.label.contains("別の人物"))
        let heading=first
        heading.tap()
        XCTAssertTrue(app.buttons["セリフを選択する"].exists)
        app.buttons["セリフを選択する"].tap()
        XCTAssertTrue(first.label.contains("選択中"))
        first.tap()
        XCTAssertTrue(app.buttons["セリフの選択を外す"].exists)
        app.buttons["セリフの選択を外す"].tap()
        heading.tap()
        app.buttons["別の人物を採用する"].tap()
        XCTAssertTrue(first.label.contains("別の人物"))
        XCTAssertFalse(first.label.contains("差分あり"))
        XCTAssertTrue(confirm.label.contains("3"))
        heading.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        XCTAssertTrue(first.label.contains("選択中"))
        heading.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.2)).tap()
        XCTAssertTrue(first.label.contains("未選択"))
        let screenshot=XCTAttachment(screenshot:app.screenshot());screenshot.name="Dialogue integrated preview";screenshot.lifetime = .keepAlways;add(screenshot)
        first.tap()
        app.buttons["ManualDialogueAssign"].tap()
        app.buttons["通常会話音声（明示指定）"].tap()
        XCTAssertTrue(confirm.label.contains("2"))
        let second = app.buttons["ManualDialogueCandidate-1"]
        second.tap()
        XCTAssertTrue(second.label.contains("選択中"))
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout:5))
        XCTAssertFalse(first.label.contains("AI候補"))
        XCTAssertTrue(second.label.contains("選択中"))
    }
}


extension IntegratedDialogueUITests {
    func testAvatarCataloguePickerReadingOrderLight() throws { try inspectAvatarPickerReadingOrder(dark: false) }
    func testAvatarCataloguePickerReadingOrderDark() throws { try inspectAvatarPickerReadingOrder(dark: true) }

    private func inspectAvatarPickerReadingOrder(dark: Bool) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               dark ? "-ManualDialogueArtworkDark" : "-ManualDialogueArtworkLight", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20))
        app.buttons["人物・声"].tap()
        let edit = app.buttons["ManualPersonAvatar-0"]
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        let choose = app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5)); choose.tap()
        let expected = [5,37,48,99,26,36,6,76,77,3,53,25,42,33,46,34,45,27,49,2,51,8,9,69,21,78,79,7,43,107,108,109,110,111,116,117,118,
                        72,74,1,40,70,47,100,71,73,103,75,64,101,102,104,105,4,54,50,56,23,98,62,61,65,55,66,52,106,67,68,122,112,113,114,115,119,120,121,
                        22,12,31,32,15,16,57,58,60,17,18,19] + Array(80...97)+[123]
        let rank = Dictionary(uniqueKeysWithValues:expected.enumerated().map { ($0.element,$0.offset) })
        let list = app.scrollViews["DialogueAvatarArtworkList"]
        XCTAssertTrue(list.waitForExistence(timeout:5))
        var visited = Set<Int>()
        for attempt in 0..<16 {
            let tiles = list.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'DialogueAvatarArtwork-'")).allElementsBoundByIndex
            let visible = tiles.filter { $0.isHittable && list.frame.intersects($0.frame) }
            let ids = try visible.map { tile in
                XCTAssertFalse(tile.label.isEmpty)
                // XCUI exposes some hidden SwiftUI descendants in its raw
                // snapshot. They must have no competing spoken label.
                XCTAssertTrue(tile.images.allElementsBoundByIndex.allSatisfy { $0.label.isEmpty },tile.debugDescription)
                return try XCTUnwrap(Int(tile.identifier.split(separator:"-").last ?? ""))
            }
            let positions = try ids.map { try XCTUnwrap(rank[$0]) }
            XCTAssertEqual(positions,positions.sorted(),"Accessibility tree order follows the visual catalogue order")
            visited.formUnion(ids)
            if attempt == 0 || visited.count == expected.count {
                let screenshot = app.screenshot()
                if attempt == 0 {
                    let cgImage = try XCTUnwrap(screenshot.image.cgImage)
                    let context = try XCTUnwrap(CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                        space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.interpolationQuality = .high
                    context.draw(cgImage,in:CGRect(x:0,y:0,width:1,height:1))
                    let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to:UInt8.self)
                    let brightness = (Int(pixel[0])+Int(pixel[1])+Int(pixel[2]))/3
                    XCTAssertTrue(dark ? brightness < 128 : brightness > 128,"Artwork sheet must actually adopt the requested appearance")
                }
                let shot = XCTAttachment(screenshot:screenshot)
                shot.name = "Avatar catalogue \(dark ? "dark" : "light") \(attempt)"; shot.lifetime = .keepAlways; add(shot)
            }
            if visited.count == expected.count { break }
            list.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.82)).press(forDuration:0.1,thenDragTo:list.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.30)))
        }
        XCTAssertEqual(visited,Set(expected))
        app.buttons["DialogueAvatarArtworkCancel"].tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        app.buttons["DialogueAvatarCancel"].tap()
    }

    func testAddCharacterWithVoiceKeepsMultipleSelectionsAndAddsRecent() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20))
        first.tap();app.buttons["セリフを選択する"].tap();app.buttons["ManualDialogueCandidate-1"].tap()
        let assign=app.buttons["ManualDialogueAssign"]
        XCTAssertTrue(assign.label.contains("2"));assign.tap()
        app.buttons["人物追加"].tap()
        let name=app.textFields["ManualDialoguePersonName"];XCTAssertTrue(name.waitForExistence(timeout:5))
        name.tap();name.typeText("Synthetic Speaker");app.buttons["ManualDialogueAddAndChooseVoice"].tap()
        let cell=app.cells["SharedSpeaker-検証用システム音声"];XCTAssertTrue(cell.waitForExistence(timeout:5));cell.tap()
        XCTAssertTrue(first.waitForExistence(timeout:5));XCTAssertTrue(first.label.contains("Synthetic Speaker"))
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-1"].label.contains("Synthetic Speaker"))
        XCTAssertFalse(assign.isEnabled)
        app.buttons["ManualDialogueCandidate-2"].tap();assign.tap()
        XCTAssertTrue(app.buttons["最近：Synthetic Speaker"].exists)
        XCTAssertTrue(app.buttons["Synthetic Speaker"].exists)
        XCTAssertFalse(app.buttons["人物: Synthetic Speaker"].exists)
    }
}

extension IntegratedDialogueUITests {
    func testBandanaReplacementKeepsExistingIDAndColorControls() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
            "-ManualDialogueSelection06","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch();let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20));first.tap();app.buttons["別の人物を採用する"].tap();app.buttons["人物・声"].tap()
        let row=app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap();let choose=app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5));choose.tap();let tile=revealArtwork(app,id:54)
        XCTAssertTrue(tile.label.contains("バンダナ・後ろ結び"));tile.tap();waitForArtworkSelection(app,choose:choose,id:54)
        XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
        let shot=XCTAttachment(screenshot:app.screenshot());shot.name="54-2 bandana editor";shot.lifetime = .keepAlways;add(shot)
        app.buttons["DialogueAvatarSave"].tap();XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5));XCTAssertEqual(try artworkID(choose),54)
        app.buttons["DialogueAvatarCancel"].tap();app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(first.waitForExistence(timeout:5));XCTAssertTrue(first.label.contains("別の人物"))
    }

    func testMaleFloppyLongAndShortHairAreSeparateChoices() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
            "-ManualDialogueSelection06","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch();let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20));first.tap();app.buttons["別の人物を採用する"].tap();app.buttons["人物・声"].tap()
        let row=app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap();let choose=app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        func pick(_ id:Int,_ title:String) {
            choose.tap();let tile=revealArtwork(app,id:id);XCTAssertTrue(tile.label.contains(title));tile.tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            let shot=XCTAttachment(screenshot:app.screenshot());shot.name="Male floppy \(id)";shot.lifetime = .keepAlways;add(shot)
        }
        pick(68,"タレ耳・男性");pick(122,"タレ耳・男性・短髪")
        app.buttons["DialogueAvatarSave"].tap();XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5));XCTAssertEqual(try artworkID(choose),122)
        pick(68,"タレ耳・男性");app.buttons["DialogueAvatarCancel"].tap();XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5));XCTAssertEqual(try artworkID(choose),122)
        app.buttons["DialogueAvatarCancel"].tap();app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(first.waitForExistence(timeout:5));XCTAssertTrue(first.label.contains("別の人物"))
    }

    func testAgePortraitChoicesKeepExistingColorControlsAndSaveCancel() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
            "-ManualDialogueSelection06","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20));first.tap();app.buttons["別の人物を採用する"].tap()
        app.buttons["人物・声"].tap()
        let row=app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap()
        let choose=app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        func pick(_ id:Int,_ title:String) {
            choose.tap();let tile=revealArtwork(app,id:id);XCTAssertTrue(tile.label.contains(title));tile.tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
            let shot=XCTAttachment(screenshot:app.screenshot());shot.name="Age portrait \(id)";shot.lifetime = .keepAlways;add(shot)
        }
        pick(109,"年配女性");pick(118,"女の子");pick(115,"年配男性");pick(121,"男の子")
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap();XCTAssertTrue(choose.waitForExistence(timeout:5));XCTAssertEqual(try artworkID(choose),121)
        pick(107,"年配女性");app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap();XCTAssertTrue(choose.waitForExistence(timeout:5));XCTAssertEqual(try artworkID(choose),121)
        app.buttons["DialogueAvatarCancel"].tap();app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(first.waitForExistence(timeout:5));XCTAssertTrue(first.label.contains("別の人物"))
    }

    func testRichPortraitVariantsAreSeparateSavedChoices() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
            "-ManualDialogueSelection06","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20)); first.tap(); app.buttons["別の人物を採用する"].tap()
        app.buttons["人物・声"].tap()
        let row=app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        let choose=app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        func pick(_ id:Int,_ title:String) {
            choose.tap(); let tile=revealArtwork(app,id:id)
            XCTAssertTrue(tile.label.contains(title)); tile.tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
            let shot=XCTAttachment(screenshot:app.screenshot()); shot.name="Rich portrait \(id) editor"; shot.lifetime = .keepAlways; add(shot)
        }
        for (id,title) in [(47,"毛先はね"),(100,"短めの毛先"),(101,"長めの前髪"),(102,"短めの前髪"),(103,"ウェーブ"),(104,"幅広"),(105,"ちょび髭・短め"),(52,"たぬき耳"),(106,"アライグマ耳")] { pick(id,title) }
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),106)
        pick(61,"丁髷（丸顔）")
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),106)
        app.buttons["DialogueAvatarCancel"].tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(first.waitForExistence(timeout:5)); XCTAssertTrue(first.label.contains("別の人物"))
        let shot=XCTAttachment(screenshot:app.screenshot()); shot.name="Raccoon ears at dialogue size"; shot.lifetime = .keepAlways; add(shot)
    }

    func testTonalBobAndFloppyEarAreSeparateSavedChoices() throws {
        continueAfterFailure = false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
            "-ManualDialogueSelection06","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20))
        first.tap(); app.buttons["別の人物を採用する"].tap()
        app.buttons["人物・声"].tap()
        let row=app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        let choose=app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        func pick(_ id:Int,_ title:String) {
            choose.tap(); let tile=revealArtwork(app,id:id)
            XCTAssertTrue(tile.label.contains(title)); tile.tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
            let shot=XCTAttachment(screenshot:app.screenshot()); shot.name="Tonal portrait \\(id) editor"; shot.lifetime = .keepAlways; add(shot)
        }
        pick(99,"斜め前髪ボブ")
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),99)
        pick(21,"垂れ耳")
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),99)
        app.buttons["DialogueAvatarCancel"].tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(first.waitForExistence(timeout:5)); XCTAssertTrue(first.label.contains("別の人物"))
        let shot=XCTAttachment(screenshot:app.screenshot()); shot.name="Saved bob at dialogue size"; shot.lifetime = .keepAlways; add(shot)
    }

    func testFullbodyArtworkFamiliesAndSavedDialogueIcons() throws {
        continueAfterFailure = false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
            "-ManualDialogueSelection06","-ManualDialogueFullbodyColors","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let first=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout:20))
        first.tap(); app.buttons["別の人物を採用する"].tap()
        XCTAssertTrue(first.label.contains("別の人物"))
        app.buttons["人物・声"].tap()
        let people=app.tables["ManualDialoguePeople"]
        func edit(_ name:String)->XCUIElement {
            let row=people.cells.containing(.staticText,identifier:name).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout:5))
            let button=row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
            button.tap()
            let choose=app.buttons["DialogueAvatarChooseArtwork"]
            XCTAssertTrue(choose.waitForExistence(timeout:5))
            return choose
        }
        func pick(_ choose:XCUIElement,_ id:Int,label:String,shot:String?=nil) throws {
            choose.tap()
            let tile=revealArtwork(app,id:id)
            XCTAssertTrue(tile.label.contains(label))
            if let shot {
                let image=XCTAttachment(screenshot:app.screenshot()); image.name=shot;image.lifetime = .keepAlways;add(image)
            }
            tile.tap();waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
            XCTAssertFalse(app.descendants(matching:.any)["DialogueAvatarFaceColor"].exists)
        }
        let choose=edit("別の人物")
        let initial=try artworkID(choose)
        for (id,label,shot) in [(84,"悪魔・男性型・飛翔","Fullbody male wings"),(87,"悪魔・女性型・飛翔","Fullbody female wings"),
                                (90,"天使・飛翔","Fullbody angel wings"),(93,"ドラゴン・飛翔","Fullbody western dragon"),
                                (97,"龍・雲流れ","Fullbody eastern dragon")] {
            try pick(choose,id,label:label,shot:shot)
        }
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertEqual(try artworkID(edit("別の人物")),initial)
        try pick(choose,97,label:"龍・雲流れ")
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertEqual(try artworkID(edit("別の人物")),97)
        try pick(choose,90,label:"天使・飛翔")
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertEqual(try artworkID(edit("別の人物")),97)
        app.buttons["DialogueAvatarCancel"].tap()
        let original="候補の長い人物名を表示する検証用の人物"
        let other=edit(original)
        try pick(other,80,label:"兵士・大盾",shot:"Fullbody spear and shield")
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertEqual(try artworkID(edit(original)),80)
        app.buttons["DialogueAvatarCancel"].tap()
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(first.waitForExistence(timeout:5)); XCTAssertTrue(first.label.contains("別の人物"))
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-1"].label.contains(original))
        XCTAssertFalse(first.label.contains("龍・雲流れ"))
        XCTAssertEqual(app.textViews["ManualDialogueDocument"].images.count,0)
        let screenshot=XCTAttachment(screenshot:app.screenshot()); screenshot.name="Fullbody speaker icons at real dialogue size, light and dark ink";screenshot.lifetime = .keepAlways;add(screenshot)
    }

    func testSelection10FemaleAdditionsSaveAndCancel() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueSelection06", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20))
        app.buttons["人物・声"].tap()
        let row = app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit = row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        let choose = app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        let initial = try artworkID(choose)
        let titles = [76:"長髪・中央分け",77:"長髪・深めの斜め分け",78:"悪魔の角・ショート",79:"悪魔の角・ロング"]
        for id in [76,77,78,79] {
            choose.tap()
            let tile = revealArtwork(app,id:id)
            XCTAssertTrue(tile.label.contains(titles[id]!))
            if id == 76 || id == 78 {
                let screenshot = XCTAttachment(screenshot:app.screenshot())
                screenshot.name = "Selection10 \(id) group at picker size"; screenshot.lifetime = .keepAlways; add(screenshot)
            }
            tile.tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
            if id == 79 {
                let screenshot = XCTAttachment(screenshot:app.screenshot())
                screenshot.name = "Selection10 selected long horns preview"; screenshot.lifetime = .keepAlways; add(screenshot)
            }
        }
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),initial)
        choose.tap(); revealArtwork(app,id:79).tap()
        waitForArtworkSelection(app,choose:choose,id:79)
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),79)
        // New portraits offer direct face color, and cancel retains the saved choice.
        choose.tap(); revealArtwork(app,id:27).tap()
        waitForArtworkSelection(app,choose:choose,id:27)
        XCTAssertFalse(app.switches["DialogueAvatarEnableFaceColor"].exists)
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),79)
        app.buttons["DialogueAvatarCancel"].tap()
    }

    func testSelection08ThreeWomenWithOptionalFaceMasksAndNewArtwork() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueSelection06", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20))
        app.buttons["人物・声"].tap()
        let row = app.tables["ManualDialoguePeople"].cells.containing(.staticText,identifier:"別の人物").firstMatch
        let edit = row.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        let choose = app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        let toggle = app.switches["DialogueAvatarEnableFaceColor"]
        for id in [5,27,37,99] {
            choose.tap(); revealArtwork(app,id:id).tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(toggle.exists)
            let shot = XCTAttachment(screenshot:app.screenshot()); shot.name = "Tonal portrait \(id)"; shot.lifetime = .keepAlways; add(shot)
        }
        for id in [50,52,69,70,71,72,73,74,75] {
            choose.tap(); revealArtwork(app,id:id).tap()
            waitForArtworkSelection(app,choose:choose,id:id)
            XCTAssertFalse(toggle.exists)
        }
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),75)
        choose.tap(); revealArtwork(app,id:69).tap()
        waitForArtworkSelection(app,choose:choose,id:69)
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),75)
        app.buttons["DialogueAvatarCancel"].tap()
    }

    func testSelection07OptionalFaceAndNewMaleArtwork() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueSelection06", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout: 20))
        app.buttons["人物・声"].tap()
        let row = app.tables["ManualDialoguePeople"].cells.containing(.staticText, identifier: "別の人物").firstMatch
        let edit = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        let choose = app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        func select(_ id: Int) throws {
            choose.tap()
            let tile = revealArtwork(app, id: id)
            XCTAssertFalse(app.buttons["DialogueAvatarArtworkDone"].exists)
            tile.tap()
            waitForArtworkSelection(app,choose:choose,id:id)
        }
        let toggle = app.switches["DialogueAvatarEnableFaceColor"]
        func checkFace() {
            XCTAssertFalse(toggle.exists)
            let picker = app.descendants(matching:.any)["DialogueAvatarFaceColor"]
            for _ in 0..<3 where !picker.isHittable { app.swipeUp() }
            XCTAssertTrue(picker.exists)
            for _ in 0..<3 where !choose.isHittable { app.swipeDown() }
        }
        func capture(_ name: String) {
            for _ in 0..<2 { app.swipeDown() }
            let attachment = XCTAttachment(screenshot:app.screenshot())
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        try select(33)
        checkFace()
        capture("Tonal 33 ink clothing and face")
        try select(40)
        checkFace()
        capture("Tonal 40 face and neck")
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),40)
        checkFace()
        for id in [66,67,68,23,98] {
            try select(id)
            XCTAssertFalse(toggle.exists)
            XCTAssertTrue((choose.value as? String)?.contains([66:"狐耳",67:"タヌキ耳",68:"タレ耳",23:"兜・大鍬形",98:"兜・長い鍬形"][id]!) == true)
        }
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout:5)); edit.tap()
        XCTAssertTrue(choose.waitForExistence(timeout:5)); XCTAssertEqual(try artworkID(choose),40)
        checkFace()
    }

    func testArtworkChoicesAndRestore() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueSelection06", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let first = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        first.tap()
        app.buttons["別の人物を採用する"].tap()
        XCTAssertTrue(first.label.contains("別の人物"))
        let dialogue = XCTAttachment(screenshot: app.screenshot())
        dialogue.name = "Selection06 chonmage at dialogue size, light and dark skin"
        dialogue.lifetime = .keepAlways
        add(dialogue)

        app.buttons["人物・声"].tap()
        func edit(_ name: String) -> XCUIElement {
            let row = app.tables["ManualDialoguePeople"].cells.containing(.staticText, identifier: name).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            let button = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
            button.tap()
            let choose = app.buttons["DialogueAvatarChooseArtwork"]
            XCTAssertTrue(choose.waitForExistence(timeout: 5))
            return choose
        }
        let choose = edit("別の人物")
        XCTAssertEqual(try artworkID(choose), 65)
        XCTAssertTrue((choose.value as? String)?.contains("丁髷（面長）") == true)
        choose.tap()
        let round = revealArtwork(app, id: 61)
        XCTAssertTrue(round.label.contains("丁髷（丸顔）"))
        let long = revealArtwork(app, id: 65)
        XCTAssertTrue(long.label.contains("丁髷（面長）"))
        XCTAssertTrue(long.isSelected)
        // The canonical order keeps them consecutive, even when the smaller
        // adaptive grid wraps the pair at a row boundary.
        if round.isHittable {
            if abs(round.frame.midY - long.frame.midY) < 2 {
                XCTAssertLessThan(round.frame.maxX, long.frame.minX)
            } else {
                XCTAssertLessThan(round.frame.midY, long.frame.midY)
            }
        }
        XCTAssertFalse(app.buttons["DialogueAvatarArtworkDone"].exists)
        let sheet = XCTAttachment(screenshot: app.screenshot())
        sheet.name = "Selection06 male artwork grid"
        sheet.lifetime = .keepAlways
        add(sheet)
        let ninja = revealArtwork(app, id: 56)
        XCTAssertTrue(ninja.label.contains("忍者"))
        ninja.tap()
        waitForArtworkSelection(app,choose:choose,id:56)
        choose.tap()
        let beard = revealArtwork(app, id: 64)
        XCTAssertTrue(beard.label.contains("短いあご髭"))
        beard.tap()
        waitForArtworkSelection(app,choose:choose,id:64)
        choose.tap()
        app.buttons["DialogueAvatarArtworkCancel"].tap()
        XCTAssertEqual(try artworkID(choose), 64)
        app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertEqual(try artworkID(edit("別の人物")), 65)

        choose.tap()
        revealArtwork(app, id: 61).tap()
        waitForArtworkSelection(app,choose:choose,id:61)
        app.buttons["DialogueAvatarSave"].tap()
        let reopened = edit("別の人物")
        XCTAssertEqual(try artworkID(reopened), 61)
        let restore = app.buttons["元のアイコンに戻す"]
        for _ in 0..<3 where !restore.isHittable { app.swipeUp() }
        restore.tap()
        let restored = edit("別の人物")
        XCTAssertTrue([27,36,40,65,43].contains(try artworkID(restored)))
        app.buttons["DialogueAvatarCancel"].tap()
    }

    func testUserAvatarFilePickerPresentationAndCancel() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
                               "-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20))
        app.buttons["人物・声"].tap()
        let avatar=app.buttons["ManualPersonAvatar-0"]
        XCTAssertTrue(avatar.waitForExistence(timeout:5));avatar.tap()
        let choose=app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout:5))
        let original=choose.value as? String
        choose.tap()
        let top=app.buttons["DialogueAvatarUserImagesJump"]
        if top.isEnabled { top.tap() }
        let importFile=app.buttons["DialogueAvatarChooseFile"]
        XCTAssertTrue(importFile.waitForExistence(timeout:5))
        importFile.tap()
        let cancel=app.buttons.matching(NSPredicate(format:"label == %@ AND identifier != %@ AND identifier != %@",
            "キャンセル","DialogueAvatarArtworkCancel","DialogueAvatarCancel")).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout:10),app.debugDescription)
        cancel.tap()
        XCTAssertTrue(importFile.waitForExistence(timeout:5))
        XCTAssertFalse(app.buttons["DialogueAvatarCropUse"].exists)
        app.buttons["DialogueAvatarArtworkCancel"].tap()
        XCTAssertEqual(choose.value as? String,original)
    }

    func testUserAvatarManagementTopAndUnusedDeletion() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
                             "-ManualDialogueImageManagementFixture","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        let used="00000000-0000-4000-8000-000000000001"
        let unused="00000000-0000-4000-8000-000000000002"
        let remaining="00000000-0000-4000-8000-000000000003"
        func enabled(_ element:XCUIElement,_ expected:Bool) {
            let predicate=NSPredicate{_,_ in element.exists && element.isEnabled == expected}
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:element)],timeout:6),.completed)
        }
        let top=app.buttons["DialogueAvatarUserImagesJump"]
        let manage=app.buttons["DialogueAvatarManageUserImages"]
        let done=app.buttons["DialogueAvatarImageManagerDone"]
        func openPicker() {
            let avatar=app.buttons["ManualPersonAvatar-0"]
            XCTAssertTrue(avatar.waitForExistence(timeout:5));avatar.tap()
            let choose=app.buttons["DialogueAvatarChooseArtwork"]
            XCTAssertTrue(choose.waitForExistence(timeout:5));choose.tap()
            XCTAssertTrue(top.waitForExistence(timeout:5))
            if top.isEnabled { top.tap() }
            enabled(top,false)
        }
        func openManager() {
            XCTAssertTrue(manage.waitForExistence(timeout:5));manage.tap()
            XCTAssertTrue(done.waitForExistence(timeout:5))
        }
        func deleteButton(_ id:String)->XCUIElement { app.buttons["DialogueAvatarDeleteImage-"+id] }
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20))
        app.buttons["人物・声"].tap()
        openPicker()
        XCTAssertEqual(top.label,"先頭へ移動")
        for artwork in [3,72] {
            _=revealArtwork(app,id:artwork)
            enabled(top,true);top.tap();enabled(top,false)
            XCTAssertTrue(manage.isHittable)
        }
        openManager()
        enabled(deleteButton(used),false)
        XCTAssertEqual(app.staticTexts["DialogueAvatarImageUsage-"+used].label,"2人が使用中")
        XCTAssertTrue(app.staticTexts["DialogueAvatarImageReference-integration-first"].label.contains("手動割り当て検証 / 候補の長い人物名"))
        XCTAssertTrue(app.staticTexts["DialogueAvatarImageReference-integration-second-2"].label.contains("手動割り当て検証 / 別の人物"))
        enabled(app.buttons["DialogueAvatarForceDeleteImage-"+used],false)
        enabled(deleteButton(unused),true)
        deleteButton(unused).tap()
        let confirmation=app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout:5))
        confirmation.buttons["キャンセル"].tap()
        enabled(deleteButton(unused),true)
        done.tap()
        let selected=app.buttons["DialogueAvatarSavedImage-"+unused]
        XCTAssertTrue(selected.waitForExistence(timeout:5))
        if !selected.isHittable { app.scrollViews["DialogueAvatarArtworkList"].swipeUp() }
        selected.tap()
        XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:5))
        let choose=app.buttons["DialogueAvatarChooseArtwork"];choose.tap()
        XCTAssertTrue(top.waitForExistence(timeout:5));if top.isEnabled {top.tap()}
        openManager()
        enabled(deleteButton(unused),false)
        XCTAssertTrue(app.staticTexts["編集中に選択されています"].exists)
        done.tap();app.buttons["DialogueAvatarArtworkCancel"].tap()
        app.buttons["DialogueAvatarCancel"].tap()
        openPicker();openManager()
        enabled(deleteButton(unused),true)
        deleteButton(unused).tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout:5))
        confirmation.buttons["画像を削除"].tap()
        XCTAssertTrue(deleteButton(unused).waitForNonExistence(timeout:5))
        enabled(deleteButton(used),false);enabled(deleteButton(remaining),true)
        done.tap()
        XCTAssertTrue(app.buttons["DialogueAvatarSavedImage-"+unused].waitForNonExistence(timeout:5))
        XCTAssertTrue(app.buttons["DialogueAvatarSavedImage-"+used].exists)
        XCTAssertTrue(app.buttons["DialogueAvatarSavedImage-"+remaining].exists)
        // Selecting a built-in artwork releases the open draft's reservation;
        // the two persisted references still require a separate confirmation.
        revealArtwork(app,id:3).tap()
        XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:5))
        choose.tap();XCTAssertTrue(top.waitForExistence(timeout:5));if top.isEnabled{top.tap()};openManager()
        let force=app.buttons["DialogueAvatarForceDeleteImage-"+used]
        enabled(force,true);force.tap()
        let forceConfirm=app.buttons["DialogueAvatarForceDeleteConfirm"]
        XCTAssertTrue(forceConfirm.waitForExistence(timeout:5))
        XCTAssertTrue(app.staticTexts["手動割り当て検証 / 別の人物"].exists)
        app.buttons["DialogueAvatarForceDeleteCancel"].tap();enabled(force,true);force.tap()
        XCTAssertTrue(forceConfirm.waitForExistence(timeout:5));for _ in 0..<4 where !forceConfirm.isHittable{app.swipeUp()};forceConfirm.tap()
        XCTAssertTrue(force.waitForNonExistence(timeout:5));enabled(deleteButton(remaining),true)
    }

    func testUserAvatarPhotoCropCancelSaveRelaunchAndReuse() throws {
        let compact = "DE12422D-DBE0-4529-B26E-A8686802EEFF"
        let tablet = "4CA49A3E-55F2-4BCD-84A5-525DD3356C54"
        func onDevice(_ id:String)->Bool {
            ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == id || Bundle.main.bundleURL.path.contains(id)
        }
        guard onDevice(compact) || onDevice(tablet) else {
            throw XCTSkip("Requires the dedicated simulator seeded with the synthetic photo")
        }
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI",
                               "-UITestingAllowRotation",
                               "-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        func openPeople() {
            XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20))
            app.buttons["人物・声"].tap()
        }
        func edit(_ index:Int) -> XCUIElement {
            let button = app.buttons["ManualPersonAvatar-\(index)"]
            XCTAssertTrue(button.waitForExistence(timeout:5)); button.tap()
            let choose=app.buttons["DialogueAvatarChooseArtwork"]
            XCTAssertTrue(choose.waitForExistence(timeout:5))
            return choose
        }
        func getUserList(_ choose:XCUIElement) {
            choose.tap()
            let jump=app.buttons["DialogueAvatarUserImagesJump"]
            XCTAssertTrue(jump.waitForExistence(timeout:5));if jump.isEnabled { jump.tap() }
            XCTAssertTrue(app.buttons["DialogueAvatarChoosePhoto"].waitForExistence(timeout:5))
        }
        func savedIDs() -> Set<String> {
            Set(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "DialogueAvatarSavedImage-"))
                .allElementsBoundByIndex.map(\.identifier))
        }
        func cropPhoto(checkGestures:Bool=false) {
            app.buttons["DialogueAvatarChoosePhoto"].tap()
            let photo = app.images.matching(identifier:"PXGGridLayout-Info").firstMatch
            XCTAssertTrue(photo.waitForExistence(timeout:8),app.debugDescription)
            photo.tap()
            let use = app.buttons["DialogueAvatarCropUse"]
            XCTAssertTrue(use.waitForExistence(timeout:15),app.debugDescription)
            let zoom=app.sliders["Dialogue_AvatarCropZoom"]
            let horizontal=app.sliders["Dialogue_AvatarCropHorizontal"]
            let vertical=app.sliders["Dialogue_AvatarCropVertical"]
            let preview=app.descendants(matching:.any).matching(identifier:"DialogueAvatarCropPreview").firstMatch
            XCTAssertTrue(zoom.exists)
            if checkGestures {
                XCTAssertTrue(preview.waitForExistence(timeout:5),app.debugDescription)
                let initial=preview.frame
                print("AvatarCrop portrait preview=\(initial.size) scroll=\(app.scrollViews["DialogueAvatarCropScroll"].frame.size)")
                XCTAssertGreaterThan(initial.width,220)
                XCTAssertEqual(initial.width,initial.height,accuracy:1)
                for control in [zoom,horizontal,vertical,app.buttons["DialogueAvatarCropCenter"],use] {
                    XCTAssertTrue(control.isHittable,"Portrait control: \(control.identifier)")
                }
                let zoomBefore=zoom.value as? String
                preview.pinch(withScale:1.8,velocity:1)
                XCTAssertNotEqual(zoom.value as? String,zoomBefore)
                let xBefore=horizontal.value as? String,yBefore=vertical.value as? String
                let start=preview.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
                let end=preview.coordinate(withNormalizedOffset:CGVector(dx:0.7,dy:0.65))
                start.press(forDuration:0.12,thenDragTo:end)
                XCTAssertNotEqual(horizontal.value as? String,xBefore)
                XCTAssertNotEqual(vertical.value as? String,yBefore)
                XCTAssertEqual(preview.frame,initial)
                let beforeSlider=preview.screenshot().pngRepresentation
                horizontal.adjust(toNormalizedSliderPosition:0.9)
                XCTAssertNotEqual(preview.screenshot().pngRepresentation,beforeSlider)
                // Rotate in the crop itself. Use only the outer edge of the
                // scroller so this gesture never begins inside the preview.
                if onDevice(compact) {
                    let priorX=horizontal.value as? String,priorY=vertical.value as? String,priorZoom=zoom.value as? String
                    XCUIDevice.shared.orientation = .landscapeLeft
                    let scroll=app.scrollViews["DialogueAvatarCropScroll"]
                    let center=app.buttons["DialogueAvatarCropCenter"]
                    XCTAssertTrue(scroll.waitForExistence(timeout:5))
                    let wide=NSPredicate { _,_ in scroll.frame.width > scroll.frame.height }
                    XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:wide,object:scroll)],timeout:8),.completed)
                    print("AvatarCrop landscape preview=\(preview.frame.size) scroll=\(scroll.frame.size)")
                    XCTAssertLessThan(preview.frame.width,initial.width)
                    for _ in 0..<5 where !center.isHittable {
                        scroll.coordinate(withNormalizedOffset:CGVector(dx:0.98,dy:0.85))
                            .press(forDuration:0.1,thenDragTo:scroll.coordinate(withNormalizedOffset:CGVector(dx:0.98,dy:0.25)))
                    }
                    XCTAssertTrue(center.isHittable)
                    XCTAssertTrue(use.isHittable)
                    XCTAssertEqual(horizontal.value as? String,priorX)
                    XCTAssertEqual(vertical.value as? String,priorY)
                    XCTAssertEqual(zoom.value as? String,priorZoom)
                    center.tap()
                    XCUIDevice.shared.orientation = .portrait
                    let tall=NSPredicate { _,_ in scroll.frame.height > scroll.frame.width }
                    XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:tall,object:scroll)],timeout:8),.completed)
                    XCTAssertNotEqual(zoom.value as? String,priorZoom)
                }
            }
            zoom.adjust(toNormalizedSliderPosition:0.4)
            use.tap()
            XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:8))
        }
        app.launch(); openPeople()
        var choose = edit(0)
        let original = try XCTUnwrap(choose.value as? String)
        getUserList(choose)
        let before = savedIDs()
        cropPhoto(checkGestures:true)
        XCTAssertEqual(choose.value as? String,"ユーザー画像")
        app.buttons["DialogueAvatarCancel"].tap()
        choose = edit(0)
        XCTAssertEqual(choose.value as? String,original)
        getUserList(choose)
        XCTAssertEqual(savedIDs(),before)
        cropPhoto()
        app.buttons["DialogueAvatarSave"].tap()
        choose = edit(0)
        XCTAssertEqual(choose.value as? String,"ユーザー画像")
        getUserList(choose)
        let after = savedIDs()
        let added = try XCTUnwrap(after.subtracting(before).first)
        XCTAssertEqual(after.count,before.count+1)
        app.buttons["DialogueAvatarArtworkCancel"].tap()
        app.buttons["DialogueAvatarCancel"].tap()
        app.terminate();app.launchArguments.removeAll { ["-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI"].contains($0) };app.launch()
        openPeople()
        choose = edit(0)
        XCTAssertEqual(choose.value as? String,"ユーザー画像")
        app.buttons["DialogueAvatarCancel"].tap()
        choose=edit(1);getUserList(choose)
        app.buttons[added].tap()
        XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:8))
        XCTAssertEqual(choose.value as? String,"ユーザー画像")
        app.buttons["DialogueAvatarSave"].tap()
        choose=edit(1)
        XCTAssertEqual(choose.value as? String,"ユーザー画像")
        getUserList(choose)
        XCTAssertTrue(app.buttons[added].isSelected)
        XCTAssertEqual(savedIDs(),after)
    }

    func testEyewearEditorPreviewSaveCancelAndUnsupported() throws {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI","-ManualDialogueImageManagementFixture","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20));app.buttons["人物・声"].tap()
        let entry=app.buttons["ManualPersonAvatar-0"],choose=app.buttons["DialogueAvatarChooseArtwork"],eye=app.buttons["DialogueAvatarEyewear"]
        XCTAssertTrue(entry.waitForExistence(timeout:5));entry.tap();XCTAssertTrue(choose.waitForExistence(timeout:5))
        func artwork(_ id:Int){choose.tap();revealArtwork(app,id:id).tap();waitForArtworkSelection(app,choose:choose,id:id)}
        func select(_ value:String){XCTAssertTrue(eye.waitForExistence(timeout:5));for _ in 0..<4 where !eye.isHittable{app.swipeUp()};eye.tap();let option=app.buttons[value];XCTAssertTrue(option.waitForExistence(timeout:5));option.tap();XCTAssertTrue(eye.label.contains(value) || (eye.value as? String)==value)}
        artwork(5);XCTAssertTrue(eye.waitForExistence(timeout:5));XCTAssertTrue(eye.label.contains("なし") || (eye.value as? String)=="なし")
        select("丸眼鏡");let shot=XCTAttachment(screenshot:app.screenshot());shot.name="05 round immediate preview";shot.lifetime = .keepAlways;add(shot);app.buttons["DialogueAvatarCancel"].tap()
        XCTAssertTrue(entry.waitForExistence(timeout:5));entry.tap();artwork(5);XCTAssertTrue(eye.label.contains("なし") || (eye.value as? String)=="なし")
        select("スクエア");app.buttons["DialogueAvatarSave"].tap();XCTAssertTrue(entry.waitForExistence(timeout:5));entry.tap();XCTAssertTrue(eye.waitForExistence(timeout:5));XCTAssertTrue(eye.label.contains("スクエア") || (eye.value as? String)=="スクエア")
        artwork(21);XCTAssertTrue(eye.label.contains("スクエア") || (eye.value as? String)=="スクエア");select("フォックス");select("モノクル")
        artwork(22);XCTAssertFalse(eye.exists);artwork(5);XCTAssertTrue(eye.waitForExistence(timeout:5));XCTAssertTrue(eye.label.contains("なし") || (eye.value as? String)=="なし");select("丸眼鏡");select("なし");app.buttons["DialogueAvatarSave"].tap();XCTAssertTrue(entry.waitForExistence(timeout:5));entry.tap();XCTAssertTrue(eye.waitForExistence(timeout:5));XCTAssertTrue(eye.label.contains("なし") || (eye.value as? String)=="なし")
        choose.tap();let top=app.buttons["DialogueAvatarUserImagesJump"];if top.isEnabled{top.tap()};let saved=app.buttons["DialogueAvatarSavedImage-00000000-0000-4000-8000-000000000002"];XCTAssertTrue(saved.waitForExistence(timeout:5));saved.tap();XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:8));XCTAssertFalse(eye.exists);app.buttons["DialogueAvatarCancel"].tap()
    }
    func testUnknownAvatarManualSelection() {
        continueAfterFailure=false
        let app=XCUIApplication();app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueIntegratedAI","-AppleLanguages","(ja)","-AppleLocale","ja_JP"];app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout:20));app.buttons["人物・声"].tap();let edit=app.buttons["ManualPersonAvatar-0"];XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap()
        let choose=app.buttons["DialogueAvatarChooseArtwork"];XCTAssertTrue(choose.waitForExistence(timeout:5));choose.tap();let unknown=revealArtwork(app,id:123);XCTAssertEqual(unknown.label,"不明");unknown.tap();XCTAssertTrue(app.scrollViews["DialogueAvatarArtworkList"].waitForNonExistence(timeout:8));XCTAssertEqual(choose.value as? String,"不明");app.buttons["DialogueAvatarSave"].tap();XCTAssertTrue(edit.waitForExistence(timeout:5));edit.tap();XCTAssertTrue(choose.waitForExistence(timeout:5));XCTAssertEqual(choose.value as? String,"不明");app.buttons["DialogueAvatarCancel"].tap()
    }
    func testEditAvatarCancelAndSave() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].waitForExistence(timeout: 20))
        app.buttons["人物・声"].tap()
        let entry = app.buttons["ManualPersonAvatar-0"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        let chooseArtwork = app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(chooseArtwork.waitForExistence(timeout: 5))
        let initialID = (try? artworkID(chooseArtwork)) ?? 27
        let alternativeID = initialID == 27 ? 36 : 27
        chooseArtwork.tap()
        XCTAssertTrue(app.staticTexts["ユーザー画像"].exists)
        XCTAssertTrue(app.buttons["DialogueAvatarChoosePhoto"].exists)
        XCTAssertTrue(app.buttons["DialogueAvatarChooseFile"].exists)
        let list = app.scrollViews["DialogueAvatarArtworkList"]
        for id in [3, 5, 6] {
            let tile = revealArtwork(app,id:id)
            XCTAssertTrue(list.frame.contains(CGPoint(x:tile.frame.midX,y:tile.frame.midY)))
        }
        let initial = revealArtwork(app, id: initialID)
        XCTAssertTrue(initial.isSelected)
        let alternative = revealArtwork(app, id: alternativeID)
        alternative.tap()
        waitForArtworkSelection(app,choose:chooseArtwork,id:alternativeID)
        chooseArtwork.tap()
        XCTAssertTrue(revealArtwork(app, id: alternativeID).isSelected)
        app.buttons["DialogueAvatarArtworkCancel"].tap()
        let shape = app.buttons["DialogueAvatarShape"]
        XCTAssertTrue(shape.waitForExistence(timeout: 5))
        shape.tap()
        app.buttons["円"].tap()
        app.buttons["DialogueAvatarCancel"].tap()
        entry.tap()
        XCTAssertTrue(shape.waitForExistence(timeout: 5))
        XCTAssertTrue(shape.label.contains("角丸") || shape.value as? String == "角丸")
        chooseArtwork.tap()
        XCTAssertTrue(revealArtwork(app, id: initialID).isSelected)
        app.buttons["DialogueAvatarArtworkCancel"].tap()
        shape.tap()
        app.buttons["円"].tap()
        let border = app.switches["DialogueAvatarBorder"]
        for _ in 0..<3 where !border.isHittable { app.swipeUp() }
        if border.value as? String != "1" {
            border.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        XCTAssertEqual(border.value as? String, "1")
        app.buttons["DialogueAvatarSave"].tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        XCTAssertTrue(shape.waitForExistence(timeout: 5))
        XCTAssertTrue(shape.label.contains("円") || shape.value as? String == "円")
        for _ in 0..<3 where !border.isHittable { app.swipeUp() }
        XCTAssertEqual(border.value as? String, "1")
        let restore = app.buttons["元のアイコンに戻す"]
        for _ in 0..<3 where !restore.isHittable { app.swipeUp() }
        restore.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        XCTAssertTrue(shape.waitForExistence(timeout: 5))
        XCTAssertTrue(shape.label.contains("角丸") || shape.value as? String == "角丸")
    }

    func testConflictWarningAtLargeTextSize() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let heading = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(heading.waitForExistence(timeout: 20))
        XCTAssertTrue(heading.label.contains("候補が分かれています"))
        XCTAssertTrue(heading.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Conflict warning with large text"
        shot.lifetime = .keepAlways
        add(shot)
        heading.tap()
        XCTAssertTrue(app.buttons["セリフを選択する"].waitForExistence(timeout: 5))
        app.buttons["セリフを選択する"].tap()
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].label.contains("選択中"))
    }

    func testDialogueAccessibilityTreeReadsVisibleTextOnceInSourceOrder() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let first = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        let document = app.textViews["ManualDialogueDocument"]
        let nodes = document.descendants(matching: .any).allElementsBoundByIndex.filter {
            $0.identifier.hasPrefix("ManualDialogueNarrative-") || $0.identifier.hasPrefix("ManualDialogueCandidate-")
        }
        XCTAssertEqual(nodes.map { $0.identifier.hasPrefix("ManualDialogueNarrative-") ? "narrative" : $0.identifier },
                       ["narrative", "ManualDialogueCandidate-0", "narrative", "ManualDialogueCandidate-1", "ManualDialogueCandidate-2"])
        XCTAssertTrue(nodes[0].label.contains("地の文"))
        XCTAssertTrue(nodes[2].label.contains("前後の文脈"))
        XCTAssertFalse(app.buttons["ManualDialogueGutter-0"].exists)
        XCTAssertTrue(first.label.contains("セリフ1"))
        XCTAssertTrue(first.label.contains("未割り当て"))
        XCTAssertTrue(first.label.contains("最初のセリフ"))
        XCTAssertTrue(first.label.contains("未選択"))
        first.tap()
        let second = app.buttons["ManualDialogueCandidate-1"]
        second.tap()
        XCTAssertTrue(first.isSelected)
        XCTAssertTrue(second.isSelected)
        let assign = app.buttons["ManualDialogueAssign"]
        XCTAssertTrue(assign.label.contains("2"))
        assign.tap()
        XCTAssertTrue(app.buttons["別の人物"].waitForExistence(timeout: 5))
        app.buttons["別の人物"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("別の人物"))
        XCTAssertTrue(second.label.contains("別の人物"))
        XCTAssertFalse(first.isSelected)
        XCTAssertFalse(second.isSelected)
        XCTAssertFalse(assign.isEnabled)
    }

    func testDecorativeAvatarsUseSpeakerNamesAndKeepArtworkControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueIntegratedAI",
                               "-ManualDialogueAccessibilitySkillName", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        let speaker = "スキル名読み上げ"
        let first = app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        let document = app.textViews["ManualDialogueDocument"]
        XCTAssertTrue(first.label.contains(speaker))
        XCTAssertTrue(first.label.contains("最初のセリフ"))
        XCTAssertEqual(first.label.components(separatedBy: speaker).count - 1, 1)
        XCTAssertEqual(document.images.count, 0)
        XCTAssertFalse(app.buttons["ManualDialogueGutter-0"].exists)
        first.tap()
        XCTAssertTrue(first.isSelected)
        app.buttons["ManualDialogueAssign"].tap()
        let destination = app.buttons[speaker]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        XCTAssertEqual(destination.label, speaker)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", speaker)).count, 1)
        // XCUI includes decorative descendants in its raw snapshot. They must
        // not contribute a named image beside the accessible assignment button.
        XCTAssertTrue(destination.images.allElementsBoundByIndex.allSatisfy { $0.label.isEmpty && $0.identifier.isEmpty })
        destination.tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains(speaker))
        XCTAssertEqual(first.label.components(separatedBy: speaker).count - 1, 1)
        XCTAssertFalse(first.isSelected)
        XCTAssertEqual(document.images.count, 0)

        app.buttons["人物・声"].tap()
        let people = app.tables["ManualDialoguePeople"]
        let row = people.cells.containing(.staticText, identifier: speaker).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(row.staticTexts.matching(NSPredicate(format: "label == %@", speaker)).count, 1)
        XCTAssertTrue(row.images.allElementsBoundByIndex.allSatisfy { $0.label.isEmpty && $0.identifier.isEmpty })
        let edit = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualPersonAvatar-'")).firstMatch
        let rename = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualPersonRename-'")).firstMatch
        let preview = row.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualPersonPreview-'")).firstMatch
        XCTAssertTrue(edit.exists)
        XCTAssertTrue(rename.exists)
        XCTAssertTrue(preview.exists)
        XCTAssertTrue(edit.label.contains(speaker))
        edit.tap()
        let choose = app.buttons["DialogueAvatarChooseArtwork"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["アイコンのプレビュー"].exists)
        XCTAssertTrue((choose.value as? String)?.contains("絵柄") == true)
        XCTAssertTrue(app.buttons["DialogueAvatarShape"].exists)
        XCTAssertTrue(app.switches["DialogueAvatarBorder"].exists)
        choose.tap()
        let ribbon = revealArtwork(app, id: 27)
        XCTAssertTrue(ribbon.label.contains("リボン"))
        ribbon.tap()
        waitForArtworkSelection(app,choose:choose,id:27)
        XCTAssertTrue(app.buttons["DialogueAvatarSave"].exists)
    }

    private func chooseThreePageRange(_ app:XCUIApplication) {
        let phases=app.buttons["AIBatchPhases"]
        XCTAssertTrue(phases.waitForExistence(timeout:8))
        let last=app.steppers["AIBatchLastPage"]
        for _ in 0..<6 where !last.isHittable {app.swipeUp()}
        let increment=last.buttons.element(boundBy:1)
        XCTAssertTrue(increment.isHittable); increment.tap(); if increment.isEnabled {increment.tap()}
    }

    private func dismissAICompletion(_ app:XCUIApplication,people:Int?=nil,dialogue:Int?=nil) {
        let alert=app.alerts["AIによる推測が終わりました"]
        XCTAssertTrue(alert.waitForExistence(timeout:25),app.debugDescription)
        var expected=["AI推測に使われたページ","経過時間："]
        if let people {expected.append("人物抽出：\(people)ページ分")}
        if let dialogue {expected.append("セリフ割り当て：\(dialogue)ページ分")}
        for part in expected {
            XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format:"label CONTAINS %@",part)).firstMatch.exists,part)
        }
        alert.buttons["OK"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout:8))
    }
    private func chooseUnifiedPhase(_ app:XCUIApplication,_ title:String) {
        let phases=app.buttons["AIBatchPhases"]
        XCTAssertTrue(phases.waitForExistence(timeout:8));phases.tap()
        let target=app.buttons[title];XCTAssertTrue(target.waitForExistence(timeout:5));target.tap()
    }




    func testBatchPageSlidersKeepRangeAndNumericControlsInSync() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion",
            "-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialogueBatchLargeRangeFixture",
            "-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:25));ai.tap()
        let firstSlider=app.sliders["AIBatchFirstSlider"]
        let lastSlider=app.sliders["AIBatchLastSlider"]
        let first=app.textFields["AIBatchFirstInput"], last=app.textFields["AIBatchLastInput"]
        for _ in 0..<6 where !firstSlider.isHittable {app.swipeUp()}
        XCTAssertTrue(firstSlider.isHittable)
        firstSlider.adjust(toNormalizedSliderPosition:0.5)
        let middle=Int(first.value as? String ?? "") ?? 0
        XCTAssertGreaterThan(middle,1)
        XCTAssertLessThan(middle,102)
        XCTAssertEqual(last.value as? String,String(middle))
        for _ in 0..<6 where !lastSlider.isHittable {app.swipeUp()}
        XCTAssertTrue(lastSlider.isHittable)
        lastSlider.adjust(toNormalizedSliderPosition:1)
        XCTAssertEqual(last.value as? String,"102")
        let minus=app.steppers["AIBatchLastPage"].buttons.element(boundBy:0)
        XCTAssertTrue(minus.isHittable);minus.tap()
        XCTAssertEqual(last.value as? String,"101")
        XCTAssertEqual(first.value as? String,String(middle))
        XCTAssertFalse(app.staticTexts["AIBatchInvalidRange"].exists)
    }

    func testLargeTextBatchConsentKeepsCancelReachable() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion",
            "-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialogueBatchLargeRangeFixture",
            "-AppleLanguages","(ja)","-AppleLocale","ja_JP",
            "-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:25));ai.tap()
        let full=app.buttons["AIBatchMaximumRange"]
        for _ in 0..<10 where !full.isHittable {app.swipeUp()}
        XCTAssertTrue(full.isHittable,app.debugDescription);full.tap()
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<10 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable,app.debugDescription);start.tap()
        let scroll=app.scrollViews["AIBatchLongConsentScroll"]
        let cancel=app.buttons["AIBatchLongConsentCancel"]
        let send=app.buttons["AIBatchLongConsentSend"]
        XCTAssertTrue(cancel.waitForExistence(timeout:20),app.debugDescription)
        XCTAssertTrue(scroll.exists)
        XCTAssertTrue(cancel.isHittable,app.debugDescription)
        XCTAssertTrue(send.isHittable,app.debugDescription)
        let originalCancelFrame=cancel.frame
        print("CONSENT_AX_MAX fixedCancelFrame=\(originalCancelFrame) sendFrame=\(send.frame)")
        let screenshot=XCTAttachment(screenshot:app.screenshot())
        screenshot.name="Batch warning on iPhone SE at maximum accessibility text size"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        for _ in 0..<3 {scroll.swipeUp()}
        let afterScroll=XCTAttachment(screenshot:app.screenshot())
        afterScroll.name="Batch warning after scrolling while actions stay fixed"
        afterScroll.lifetime = .keepAlways
        add(afterScroll)
        XCTAssertTrue(cancel.isHittable,app.debugDescription)
        XCTAssertEqual(cancel.frame.minY,originalCancelFrame.minY,accuracy:1)
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout:5))
        XCTAssertTrue(start.isEnabled)
        XCTAssertFalse(app.staticTexts["AIBatchProgress"].exists)
        XCTAssertFalse(app.buttons["AIAnalysisCancel"].exists)
    }

    func testLargeBatchWarningSendsWhenExplicitlyApproved() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion",
            "-ManualDialogueBatchFixture","-ManualDialogueBatchLargeRangeFixture","-AIAnalysisTestingSlow",
            "-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:25));ai.tap()
        let full=app.buttons["AIBatchMaximumRange"]
        for _ in 0..<7 where !full.isHittable {app.swipeUp()}
        XCTAssertTrue(full.isHittable);full.tap()
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<7 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap()
        let send=app.buttons["AIBatchLongConsentSend"],stop=app.buttons["AIAnalysisCancel"]
        XCTAssertTrue(send.waitForExistence(timeout:15),app.debugDescription)
        XCTAssertFalse(stop.exists)
        send.tap()
        XCTAssertTrue(stop.waitForExistence(timeout:15),app.debugDescription)
        XCTAssertFalse(send.exists)
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout:10))
    }

    func testBatchFullRangeToggleAndLargeConsentCancel() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialogueBatchLargeRangeFixture","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"];XCTAssertTrue(ai.waitForExistence(timeout:20));ai.tap()
        let toggle=app.buttons["AIBatchMaximumRange"]
        XCTAssertTrue(toggle.waitForExistence(timeout:8))
        for _ in 0..<6 where !toggle.isHittable {app.swipeUp()}
        XCTAssertTrue(toggle.label.contains("102ページ"));toggle.tap()
        XCTAssertTrue(toggle.label.contains("最小範囲"));toggle.tap()
        XCTAssertTrue(toggle.label.contains("102ページ"));toggle.tap()
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<6 where !start.isHittable {app.swipeUp()}
        start.tap()
        let cancel=app.buttons["AIBatchLongConsentCancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout:20))
        let warning=app.staticTexts["AIBatchLongWarning"]
        XCTAssertTrue(warning.exists,app.debugDescription)
        XCTAssertTrue(warning.label.contains("10ページを超える"))
        XCTAssertTrue(warning.label.contains("後のページに波及"))
        XCTAssertTrue(warning.label.contains("利用枠も相応に消費"))
        let sentPages=app.staticTexts["AIBatchLongConsentDetails"]
        XCTAssertTrue(sentPages.label.contains("AI推測に使われるページ"))
        XCTAssertTrue(sentPages.label.contains("人物抽出：102ページ分"))
        XCTAssertTrue(app.buttons["AIBatchLongConsentSend"].exists)
        cancel.tap()
        XCTAssertTrue(start.isEnabled)
        XCTAssertFalse(app.staticTexts["AIBatchProgress"].exists)
        XCTAssertFalse(app.buttons["AIAnalysisCancel"].exists)
        XCTAssertFalse(app.buttons["AIBatchMode"].exists)
        let first=app.textFields["AIBatchFirstInput"]
        for _ in 0..<6 where !first.isHittable {app.swipeDown()}
        XCTAssertTrue(first.isHittable)
        first.tap()
        first.typeText("999")
        let invalid=app.staticTexts["AIBatchInvalidRange"]
        XCTAssertTrue(invalid.waitForExistence(timeout:5))
        XCTAssertFalse(start.exists && start.isEnabled)
        first.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:3))
        first.typeText("1") // 1 → 11 regardless of which side of the single digit received the caret.
        XCTAssertEqual(first.value as? String,"11")
        let last=app.textFields["AIBatchLastInput"]
        XCTAssertEqual(last.value as? String,"102")
        for _ in 0..<6 where !toggle.isHittable {app.swipeUp()}
        toggle.tap() // Minimum now means the directly entered first page.
        XCTAssertEqual(last.value as? String,"11")
        let step=app.steppers["AIBatchLastPage"].buttons.element(boundBy:1)
        for _ in 0..<6 where !step.isHittable {app.swipeDown()}
        XCTAssertTrue(step.isHittable);step.tap()
        XCTAssertEqual(last.value as? String,"12")
        for _ in 0..<6 where !start.isHittable {app.swipeUp()}
        start.tap()
        let send=app.alerts.buttons["送信して推測する"]
        XCTAssertTrue(send.waitForExistence(timeout:10))
        XCTAssertFalse(warning.exists)
        send.tap()
        dismissAICompletion(app)
        XCTAssertTrue(app.buttons["ManualDialogueAI"].waitForExistence(timeout:30))
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].exists)
        XCTAssertFalse(start.exists)
        XCTAssertFalse(app.buttons["AIBatchApply"].exists)
        XCTAssertFalse(app.buttons["AIBatchUndoAuto"].exists)
    }


    func testBatchExactDiagnosticAndSuccessfulResumeReturnToEditor() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialogueBatchFailOnce","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let editor=app.buttons["ManualDialogueAI"],start=app.buttons["AIBatchStart"]
        XCTAssertTrue(editor.waitForExistence(timeout:30));editor.tap()
        func submit() {
            for _ in 0..<7 where !start.isHittable {app.swipeUp()}
            XCTAssertTrue(start.isHittable,app.debugDescription);start.tap()
            let send=app.alerts.buttons["送信して推測する"]
            XCTAssertTrue(send.waitForExistence(timeout:10));send.tap()
        }
        submit()
        XCTAssertTrue(app.alerts.buttons["OK"].waitForExistence(timeout: 15))
        app.alerts.buttons["OK"].tap()
        let diagnostic=app.buttons["AIBatchFailureDiagnostics"]
        for _ in 0..<7 where !diagnostic.isHittable {app.swipeUp()}
        XCTAssertTrue(diagnostic.waitForExistence(timeout:12),app.debugDescription)
        XCTAssertFalse(editor.isHittable)
        diagnostic.tap()
        let diagnosticText=app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","json-syntax")).firstMatch
        XCTAssertTrue(diagnosticText.waitForExistence(timeout:10),app.debugDescription)
        XCTAssertTrue(app.buttons["AIResponseLogCopy"].exists)
        // Saving full AI response bodies is deliberately disabled for this connection.
        XCTAssertFalse(app.staticTexts["AIAnalysisFailureLogUnavailable"].exists)
        app.navigationBars.buttons["BackButton"].tap()
        submit()
        XCTAssertTrue(editor.waitForExistence(timeout:30),app.debugDescription)
        dismissAICompletion(app,people:1,dialogue:1)
        XCTAssertTrue(app.buttons["ManualDialogueCandidate-0"].label.contains("Synthetic A"))
        XCTAssertFalse(start.exists)
    }

    func testOrdinaryPeopleAIShowsGroundedAliasAndOpensNameEditorWithoutAutoMerge() {
        checkOrdinaryGroundedAlias(registeredOwner:false)
    }

    func testOrdinaryPeopleAINamesRegisteredAliasOwnerBeforeMergePreview() {
        checkOrdinaryGroundedAlias(registeredOwner:true)
    }

    private func checkOrdinaryGroundedAlias(registeredOwner:Bool) {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialogueAliasSuggestionFixture","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        if registeredOwner {app.launchArguments.append("-ManualDialogueAliasExistingOwnerFixture")}
        app.launch()
        let entry=app.buttons["ManualDialoguePeople"],ai=app.buttons["ManualPeopleAI"]
        XCTAssertTrue(entry.waitForExistence(timeout:30));entry.tap()
        XCTAssertTrue(ai.waitForExistence(timeout:8));ai.tap()
        chooseUnifiedPhase(app,"人物抽出だけ")
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<7 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap()
        let send=app.alerts.buttons["送信して推測する"]
        XCTAssertTrue(send.waitForExistence(timeout:10));send.tap()
        XCTAssertTrue(ai.waitForExistence(timeout:30))
        dismissAICompletion(app,people:1,dialogue:0)
        let row=app.cells["ManualPeopleAliasSuggestion-0"]
        for _ in 0..<5 where !row.isHittable {app.swipeUp()}
        XCTAssertTrue(row.waitForExistence(timeout:12),app.debugDescription)
        let ownerText="「エーさん」は登録済みの「Synthetic B」の別名です"
        if registeredOwner {XCTAssertTrue(row.label.contains(ownerText),row.label)}
        row.tap()
        let review=app.alerts.firstMatch
        XCTAssertTrue(review.staticTexts.containing(NSPredicate(format:"label CONTAINS %@","Synthetic Aはエーさんと呼ばれていた。")).firstMatch.exists)
        if registeredOwner {
            XCTAssertTrue(review.staticTexts.containing(NSPredicate(format:"label CONTAINS %@",ownerText)).firstMatch.exists)
            XCTAssertFalse(review.buttons["名前・別名の編集で確認"].exists)
            review.buttons["Synthetic BをSynthetic Aへ統合する内容を確認"].tap()
            let merge=app.alerts["人物を統合しますか？"]
            XCTAssertTrue(merge.waitForExistence(timeout:8))
            XCTAssertTrue(merge.staticTexts.containing(NSPredicate(format:"label CONTAINS %@","Synthetic BをSynthetic Aへ統合します。")).firstMatch.exists)
            merge.buttons["キャンセル"].tap()
            XCTAssertTrue(row.waitForExistence(timeout:8),"Preview and cancellation leave both characters and the suggestion intact.")
            return
        }
        review.buttons["名前・別名の編集で確認"].tap()
        let alias=app.textViews["ManualCharacterAliases"]
        XCTAssertTrue(alias.waitForExistence(timeout:8))
        XCTAssertEqual(alias.value as? String,"エーさん")
    }

    func testPostAnalysisAudioReportsActualVoicevoxOutcomeInOrdinaryFlow() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion",
            "-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialoguePostAIAudioFixture",
            "-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        // The app deliberately does not bundle VVMs. Default coverage uses a
        // nonexistent style. A dedicated offline simulator may seed test 0.vvm
        // and set this runner environment key to additionally verify real WAVs.
        let localModel=ProcessInfo.processInfo.environment["KOTO_POST_AI_USE_LOCAL_TEST_VVM"]=="1"
        if !localModel {app.launchArguments.append("-ManualDialoguePostAIMissingModelFixture")}
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:25));ai.tap()
        chooseUnifiedPhase(app,"セリフ割り当てだけ")
        let option=app.switches["AIBatchPrepareAudio"]
        for _ in 0..<7 where !option.isHittable {app.swipeUp()}
        XCTAssertTrue(option.isHittable);option.coordinate(withNormalizedOffset:CGVector(dx:0.91,dy:0.5)).tap()
        XCTAssertEqual(option.value as? String,"1")
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<7 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap()
        let send=app.alerts.buttons["送信して推測する"]
        XCTAssertTrue(send.waitForExistence(timeout:10));send.tap()
        let analysisSummary=app.alerts["AIによる推測が終わりました"]
        let progress=app.alerts["事前生成音声を作成中……"]
        let complete=app.alerts[localModel ? "事前生成音声の作成が完了しました" : "事前生成音声を作成できませんでした"]
        let firstNotice=app.alerts.matching(NSPredicate(format:"label IN %@", ["AIによる推測が終わりました",
            "事前生成音声を作成中……",localModel ? "事前生成音声の作成が完了しました" : "事前生成音声を作成できませんでした"])).firstMatch
        XCTAssertTrue(firstNotice.waitForExistence(timeout:25),app.debugDescription)
        XCTAssertFalse(analysisSummary.exists,"An opted-in run with a target goes straight to the audio notice.")
        if progress.exists {
            XCTAssertEqual(progress.buttons.count,1)
            XCTAssertTrue(progress.staticTexts.matching(NSPredicate(format:"label MATCHES %@", #"1/1ページ目 (100|[0-9]{1,2})%"#)).firstMatch.exists)
            progress.buttons["OK"].tap()
        }
        XCTAssertTrue(complete.waitForExistence(timeout:localModel ? 60 : 12),app.debugDescription)
        let expected=localModel ? "1ページ目まで、対象の音声を作成しました。" : "VOICEVOX音声モデルが入っていない"
        XCTAssertTrue(complete.staticTexts.containing(NSPredicate(format:"label CONTAINS %@",expected)).firstMatch.exists)
        complete.buttons["OK"].tap()
    }

    func testPostAnalysisAudioOptionDefaultsOffAndHidesForPeopleOnly() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion",
            "-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:25));ai.tap()
        let option=app.switches["AIBatchPrepareAudio"]
        for _ in 0..<7 where !option.exists {app.swipeUp()}
        XCTAssertTrue(option.exists,app.debugDescription)
        XCTAssertEqual(option.value as? String,"0")
        for _ in 0..<5 where !option.isHittable {app.swipeUp()}
        XCTAssertTrue(option.isHittable);option.coordinate(withNormalizedOffset:CGVector(dx:0.91,dy:0.5)).tap()
        XCTAssertEqual(option.value as? String,"1")
        app.navigationBars.buttons.element(boundBy:0).tap()
        XCTAssertTrue(ai.waitForExistence(timeout:10));ai.tap()
        for _ in 0..<7 where !option.exists {app.swipeUp()}
        XCTAssertEqual(option.value as? String,"1")
        let phases=app.buttons["AIBatchPhases"]
        for _ in 0..<7 where !phases.isHittable {app.swipeDown()}
        chooseUnifiedPhase(app,"人物抽出だけ")
        XCTAssertFalse(option.exists)
    }

    func testSuccessfulCharacterBatchReturnsToCharactersScreen() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let peopleEntry=app.buttons["ManualDialoguePeople"], peopleAI=app.buttons["ManualPeopleAI"]
        XCTAssertTrue(peopleEntry.waitForExistence(timeout:30));peopleEntry.tap()
        XCTAssertTrue(peopleAI.waitForExistence(timeout:8));peopleAI.tap()
        chooseUnifiedPhase(app,"人物抽出だけ")
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<7 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap()
        let send=app.alerts.buttons["送信して推測する"]
        XCTAssertTrue(send.waitForExistence(timeout:10));send.tap()
        XCTAssertTrue(peopleAI.waitForExistence(timeout:30),app.debugDescription)
        dismissAICompletion(app,people:1,dialogue:0)
        let people=app.tables["ManualDialoguePeople"]
        let newPerson=people.cells.containing(.staticText,identifier:"次郎").firstMatch
        let existingPerson=people.cells.containing(.staticText,identifier:"Synthetic A").firstMatch
        let badge=NSPredicate(format:"label BEGINSWITH %@","AIによる推測")
        XCTAssertTrue(newPerson.staticTexts.matching(badge).firstMatch.exists)
        XCTAssertTrue(existingPerson.exists)
        XCTAssertFalse(existingPerson.staticTexts.matching(badge).firstMatch.exists)
        XCTAssertFalse(start.exists)
    }

    func testCompletedAIReviewAcceptsPageAndRejectsRangeWithoutChangingManualAssignment() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-ManualDialogueAIReviewFixture","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"], review=app.buttons["ManualDialogueAIReview"]
        XCTAssertTrue(ai.waitForExistence(timeout:25))
        XCTAssertTrue(review.waitForExistence(timeout:10))
        XCTAssertFalse(review.isEnabled)
        ai.tap()
        let full=app.buttons["AIBatchMaximumRange"]
        for _ in 0..<7 where !full.isHittable {app.swipeUp()}
        XCTAssertTrue(full.isHittable);full.tap()
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<7 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap()
        let send=app.alerts.buttons["送信して推測する"]
        XCTAssertTrue(send.waitForExistence(timeout:10));send.tap()
        XCTAssertTrue(review.waitForExistence(timeout:30))
        dismissAICompletion(app)
        let enabled=NSPredicate(format:"enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:enabled,object:review)],timeout:8),.completed)
        let first=app.buttons["ManualDialogueCandidate-0"], manual=app.buttons["ManualDialogueCandidate-2"]
        XCTAssertTrue(first.waitForExistence(timeout:10));XCTAssertTrue(first.label.contains("AIによる推測"),first.label)
        XCTAssertTrue(manual.label.contains("通常会話音声"),manual.label)
        review.tap()
        let pending=app.staticTexts["ManualDialogueAIReviewPendingPages"]
        XCTAssertTrue(pending.waitForExistence(timeout:8))
        XCTAssertEqual(pending.label,"1–2")
        let startPage=app.textFields["ManualDialogueAIReviewFirst"]
        XCTAssertEqual(startPage.value as? String,"1")
        XCTAssertTrue(app.sliders["ManualDialogueAIReviewFirstSlider"].exists)
        let last=app.textFields["ManualDialogueAIReviewLast"]
        let plus=app.buttons["ManualDialogueAIReviewLastStepper-Increment"]
        for _ in 0..<3 where !plus.isHittable { app.swipeUp() }
        XCTAssertTrue(plus.isHittable);plus.tap()
        XCTAssertEqual(last.value as? String,"2")
        app.buttons["ManualDialogueAIReviewLastStepper-Decrement"].tap()
        XCTAssertEqual(last.value as? String,"1")
        let all=app.switches["ManualDialogueAIReviewAll"]
        for _ in 0..<3 where !all.isHittable { app.swipeDown() }
        XCTAssertTrue(all.isHittable)
        // On compact-width SwiftUI forms the accessibility switch spans the
        // row, but the tappable UIKit switch is on its trailing edge.
        func toggleAll() {
            all.coordinate(withNormalizedOffset:CGVector(dx:0.91,dy:0.5)).tap()
        }
        toggleAll()
        XCTAssertTrue(startPage.waitForNonExistence(timeout:5),app.debugDescription)
        XCTAssertTrue(app.staticTexts["ManualDialogueAIReviewPageCount"].label.contains("2 / 2"))
        toggleAll()
        XCTAssertTrue(startPage.waitForExistence(timeout:5))
        let nextReview=app.buttons["ManualDialogueAIReviewContinue"]
        for _ in 0..<3 where !nextReview.isHittable { app.swipeUp() }
        XCTAssertTrue(nextReview.isHittable);nextReview.tap()
        let accept=app.alerts.buttons["確定"]
        XCTAssertTrue(accept.waitForExistence(timeout:8))
        let alert=app.alerts.firstMatch
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","マークが消えます")).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","人物割り当てが未設定に戻ります")).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format:"label CONTAINS %@","人物は削除されます")).firstMatch.exists)
        accept.tap()
        XCTAssertFalse(first.label.contains("AIによる推測"),first.label)
        XCTAssertTrue(first.label.contains("Synthetic A"),first.label)
        XCTAssertTrue(review.isEnabled) // Still pending on page 2.
        let next=app.buttons["次ページ"]
        XCTAssertTrue(next.isHittable);next.tap()
        let pageTwo=NSPredicate(format:"label CONTAINS %@","ページを切り替えました")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:pageTwo,object:first)],timeout:8),.completed)
        XCTAssertTrue(first.label.contains("AIによる推測"),first.label)
        review.tap() // Only page 2 has pending results now; no range entry needed.
        let reject=app.alerts.buttons["却下"]
        XCTAssertTrue(reject.waitForExistence(timeout:8),app.debugDescription);reject.tap()
        XCTAssertFalse(first.label.contains("AIによる推測"),first.label)
        XCTAssertFalse(first.label.contains("Synthetic A"),first.label)
        let disabled=NSPredicate(format:"enabled == false")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:disabled,object:review)],timeout:8),.completed)
        app.buttons["前ページ"].tap()
        let pageOne=NSPredicate(format:"label CONTAINS %@","最初のセリフです")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:pageOne,object:first)],timeout:8),.completed)
        XCTAssertTrue(first.label.contains("Synthetic A"),first.label)
        XCTAssertTrue(manual.label.contains("通常会話音声"),manual.label)
    }

    func testBatchProgressModalBlocksTabAndStopsWhenBackgrounded() throws {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueUITestingMainTabs","-AIAnalysisTestingSlow","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["ManualDialogueAI"].waitForExistence(timeout:30));app.buttons["ManualDialogueAI"].tap()
        chooseThreePageRange(app)
        let settings=app.buttons["設定"].firstMatch;XCTAssertTrue(settings.waitForExistence(timeout:5))
        let start=app.buttons["AIBatchStart"],waiting=app.staticTexts["AIに問い合わせています"],stop=app.buttons["AIAnalysisCancel"]
        func startRun(){
            XCTAssertTrue(start.waitForExistence(timeout:8));for _ in 0..<6 where !start.isHittable{app.swipeUp()}
            let enabled=NSPredicate(format:"enabled == true");XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:enabled,object:start)],timeout:10),.completed)
            start.tap();let send=app.alerts.buttons["送信して推測する"];XCTAssertTrue(send.waitForExistence(timeout:5));send.tap()
            XCTAssertTrue(waiting.waitForExistence(timeout:6));XCTAssertTrue(stop.waitForExistence(timeout:6),app.debugDescription)
            XCTAssertTrue(stop.isHittable)
        }
        func expectStopped(){
            XCTAssertTrue(waiting.waitForNonExistence(timeout:10))
            XCTAssertTrue(start.waitForExistence(timeout:15))
            XCTAssertFalse(app.buttons["ManualDialogueBatchAdopt"].exists)
            let ready=NSPredicate(format:"enabled == true")
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:ready,object:start)],timeout:10),.completed)
        }
        startRun()
        XCTAssertTrue(app.staticTexts["AIAnalysisKeepOpen"].label.contains("バックグラウンドにすると推測を中断"))
        // Verify the actual behind-sheet accessibility control rather than
        // screen coordinates that can overlap the sheet's Stop button.
        XCTAssertFalse(settings.isHittable)
        app.swipeDown();XCTAssertTrue(waiting.exists)
        let pageTwo=NSPredicate(format:"label CONTAINS %@","2ページ")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:pageTwo,object:app.staticTexts["AIAnalysisWaitProgress"])],timeout:45),.completed)
        XCUIDevice.shared.press(.home);app.activate();expectStopped()
        startRun();stop.tap();expectStopped()
        let back=app.navigationBars.buttons.element(boundBy:0)
        XCTAssertTrue(back.isHittable);back.tap()
        let firstLine=app.buttons["ManualDialogueCandidate-0"]
        XCTAssertTrue(firstLine.waitForExistence(timeout:10))
        XCTAssertTrue(firstLine.label.contains("Synthetic A"),firstLine.label)
        XCTAssertTrue(app.buttons["ManualDialogueBatchResume"].exists)
        XCTAssertFalse(app.buttons["ManualDialogueBatchAdopt"].exists)
    }




    func testUnifiedAIExplainsEmptyCastAndDisablesSpeakerOnly() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueNoCastFixture","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:20));ai.tap()
        let phases=app.buttons["AIBatchPhases"]
        XCTAssertTrue(phases.waitForExistence(timeout:8))
        XCTAssertTrue(app.staticTexts["AIBatchNoCast"].exists)
        phases.tap()
        XCTAssertTrue(app.buttons["人物抽出だけ"].waitForExistence(timeout:5))
        XCTAssertTrue(app.buttons["人物抽出とセリフ割り当て"].exists)
        XCTAssertFalse(app.buttons["セリフ割り当てだけ"].exists)
        XCTAssertFalse(app.alerts.buttons["送信して推測する"].exists)
    }


}

extension IntegratedDialogueUITests {
    func testPeopleExtractionSkipsCompletedPageByDefaultAndCanRunAgain() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion","-ManualDialogueBatchFixture","-ManualDialogueBatchFast","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let entry=app.buttons["ManualDialoguePeople"],ai=app.buttons["ManualPeopleAI"]
        XCTAssertTrue(entry.waitForExistence(timeout:30));entry.tap()
        let start=app.buttons["AIBatchStart"],skip=app.switches["AIBatchSkipEarlierPeople"]
        func open() {
            XCTAssertTrue(ai.waitForExistence(timeout:10));ai.tap()
            chooseUnifiedPhase(app,"人物抽出だけ")
            for _ in 0..<7 where !start.isHittable {app.swipeUp()}
            XCTAssertTrue(start.isHittable)
        }
        func send() {
            let button=app.alerts.buttons["送信して推測する"]
            XCTAssertTrue(button.waitForExistence(timeout:10),app.debugDescription);button.tap()
            XCTAssertTrue(ai.waitForExistence(timeout:30))
            dismissAICompletion(app,people:1,dialogue:0)
        }
        open();XCTAssertEqual(skip.value as? String,"1");start.tap();send()
        XCTAssertTrue(app.tables["ManualDialoguePeople"].staticTexts["次郎"].exists)
        open()
        let completed=app.staticTexts["AIBatchCompletedPeopleRange"]
        XCTAssertTrue(completed.waitForExistence(timeout:10))
        XCTAssertTrue(completed.label.contains("人物抽出済み：1"),completed.label)
        XCTAssertEqual(skip.value as? String,"1");start.tap()
        let noSend=app.alerts["選んだページには送信する処理がありません。"]
        XCTAssertTrue(noSend.waitForExistence(timeout:10))
        XCTAssertEqual(noSend.buttons.count,1)
        XCTAssertTrue(noSend.staticTexts.containing(NSPredicate(format:"label CONTAINS %@","省略される処理(AIによる人物推測を行った事があるページ)")).firstMatch.exists)
        noSend.buttons["OK"].tap()
        for _ in 0..<5 where !skip.isHittable {app.swipeDown()}
        XCTAssertTrue(skip.isHittable);skip.coordinate(withNormalizedOffset:CGVector(dx:0.91,dy:0.5)).tap()
        XCTAssertEqual(skip.value as? String,"0")
        for _ in 0..<6 where !start.isHittable {app.swipeUp()}
        start.tap();send()
        XCTAssertEqual(app.tables["ManualDialoguePeople"].staticTexts.matching(identifier:"次郎").count,1)
        open()
        XCTAssertEqual(skip.value as? String,"0","Reopening during the same app launch remembers the opt-out.")
    }
}

extension IntegratedDialogueUITests {
    func testOrdinaryBatchShowsLiveElapsedAndNewestCompletedPhasesBeforeStop() {
        continueAfterFailure=false
        let app=XCUIApplication()
        app.launchArguments=["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueAICompletion",
            "-ManualDialogueBatchFixture","-AIAnalysisTestingSlow","-AppleLanguages","(ja)","-AppleLocale","ja_JP"]
        app.launch()
        let ai=app.buttons["ManualDialogueAI"]
        XCTAssertTrue(ai.waitForExistence(timeout:25));ai.tap()
        let maximum=app.buttons["AIBatchMaximumRange"]
        for _ in 0..<7 where !maximum.isHittable {app.swipeUp()}
        XCTAssertTrue(maximum.isHittable);maximum.tap()
        let start=app.buttons["AIBatchStart"]
        for _ in 0..<7 where !start.isHittable {app.swipeUp()}
        XCTAssertTrue(start.isHittable);start.tap()
        let send=app.alerts.buttons["送信して推測する"]
        XCTAssertTrue(send.waitForExistence(timeout:10));send.tap()
        let elapsed=app.staticTexts["AIAnalysisElapsed"],old=app.staticTexts["AIAnalysisRecent-1-people"]
        XCTAssertTrue(elapsed.waitForExistence(timeout:8))
        let initial=elapsed.label
        XCTAssertTrue(initial.hasPrefix("経過時間："))
        XCTAssertFalse(old.exists)
        let ticking=XCTNSPredicateExpectation(predicate:NSPredicate(format:"label != %@",initial),object:elapsed)
        XCTAssertEqual(XCTWaiter.wait(for:[ticking],timeout:5),.completed)
        XCTAssertFalse(old.exists,"The elapsed timer must update before the first response.")
        XCTAssertTrue(old.waitForExistence(timeout:15))
        let latest=app.staticTexts["AIAnalysisRecent-1-dialogue"]
        XCTAssertTrue(latest.waitForExistence(timeout:15))
        XCTAssertTrue(latest.label.contains("セリフ割り当て"));XCTAssertTrue(old.label.contains("人物抽出"))
        XCTAssertLessThan(latest.frame.minY,old.frame.minY)
        let stop=app.buttons["AIAnalysisCancel"]
        XCTAssertTrue(stop.isHittable);stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout:8))
    }
}
