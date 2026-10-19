import XCTest

final class ManualDialogueUITests: XCTestCase {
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
    private func addPerson(_ app: XCUIApplication, _ name: String) {
        app.buttons["人物・声"].tap(); app.buttons["人物追加"].tap()
        let field = app.textFields["ManualDialoguePersonName"]
        XCTAssertTrue(field.waitForExistence(timeout: 3)); field.tap(); field.typeText(name)
        app.alerts.buttons["保存"].tap()
        XCTAssertTrue(app.tables["ManualDialoguePeople"].staticTexts[name].waitForExistence(timeout: 3))
    }
    func testManualAssignmentPersistsAndSelectionClearKeepsSavedAssignments() throws {
        let app = launch()
        addPerson(app, "人物A")
        app.tables.staticTexts["人物A"].tap(); app.buttons["声を選択"].tap()
        XCTAssertFalse(app.buttons["検証用Irodori非対応"].exists)
        app.buttons["検証用システム音声"].tap()
        XCTAssertTrue(app.buttons["検証用システム音声"].waitForNonExistence(timeout: 5)); back(app)
        quote(app, 0).tap(); quote(app, 1).tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label, "割り当て（2）")
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["人物: 人物A"].tap()
        XCTAssertTrue(quote(app, 0).label.contains("人物: 人物A")); XCTAssertTrue(quote(app, 1).label.contains("未選択"))
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled)
        app.buttons["セリフの割り当て一覧"].tap(); app.buttons["ManualDialogueReselectRecent"].tap()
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
        // Existing speaker settings displays its own completion dialog.
        XCTAssertTrue(app.buttons["OK"].firstMatch.waitForExistence(timeout: 5)); app.buttons["OK"].firstMatch.tap()
        back(app)
        app.tables.staticTexts["新しい声の人物"].tap(); app.buttons["声を選択"].tap()
        XCTAssertTrue(app.buttons[name].waitForExistence(timeout: 5)); app.buttons[name].tap()
        XCTAssertTrue(app.buttons[name].waitForNonExistence(timeout: 5))
        // The empty-voice picker also exposes creation; verify its sheet dismisses before navigation.
        app.tables.staticTexts["新しい声の人物"].tap(); app.buttons["声を選択"].tap()
        app.buttons["話者設定を作成・編集"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 5)); back(app); back(app)
        quote(app, 0).tap(); app.buttons["ManualDialogueAssign"].tap(); app.buttons["人物: 新しい声の人物"].tap()
        XCTAssertTrue(quote(app, 0).label.contains(name))
    }
    func testLongTextScrollAndPeopleReturn() throws {
        let app = launch(["-ManualDialogueUITestingLong"])
        let document = app.textViews["ManualDialogueDocument"]
        for _ in 0..<4 { document.swipeUp() }
        screenshot(app, "fulltext-long-scrolled")
        // Query using current on-screen elements, without scanning the raw text on each tap.
        let candidates = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'ManualDialogueCandidate-'"))
        var chosen: XCUIElement?
        for i in 0..<min(candidates.count, 180) { let q = candidates.element(boundBy: i); if q.isHittable { chosen = q; break } }
        XCTAssertNotNil(chosen)
        let id = chosen!.identifier; chosen!.tap()
        app.buttons["人物・声"].tap(); back(app)
        XCTAssertTrue(app.buttons[id].isHittable); XCTAssertTrue(app.buttons[id].label.contains("選択中"))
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
        XCTAssertTrue(raw.hasPrefix("「甲」『乙』「丙」"))
        let firstName = "エリザベート・フォン・ローゼンベルク", secondName = "アレクサンドラ・フォン・ヴィンターフェルト", thirdName = "クリスティアーネ・フォン・ヴァルトシュタイン"
        let q = quote(app, 0)
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: q.frame.midY)).tap()
        let labels = app.tables["ManualDialogueLabels"]
        XCTAssertTrue(labels.waitForExistence(timeout: 5))
        for (index,name) in [firstName,secondName,thirdName].enumerated() {
            let row = labels.cells["ManualDialogueLabel-\(index)"]
            for _ in 0..<4 { if row.exists && row.isHittable { break }; labels.swipeUp() }
            XCTAssertTrue(row.exists); XCTAssertTrue(row.label.contains(name))
        }
        screenshot(app, "feedback-names-full")
        let reveal = labels.descendants(matching: .any).matching(identifier: "ManualDialogueReveal-2").firstMatch
        for step in 0..<12 {
            let exists = reveal.exists
            if exists && reveal.isHittable { break }
            let frame = exists ? reveal.frame : CGRect.zero
            print("ManualDialogue.RevealProbe step=\(step) exists=\(exists) frame=\(frame) table=\(labels.frame)")
            let belowTop = app.navigationBars.firstMatch.frame.maxY + 12
            let direction: CGFloat = exists && frame.maxY < belowTop + 30 ? 1 : -1
            let start = labels.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: direction > 0 ? 0.45 : 0.65))
            let end = labels.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: direction > 0 ? 0.65 : 0.45))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        if !reveal.isHittable {
            let diagnostic = XCTAttachment(string: app.debugDescription); diagnostic.name = "feedback-detail-elements"; diagnostic.lifetime = .keepAlways; add(diagnostic)
            screenshot(app, "feedback-detail-unreachable")
        }
        XCTAssertTrue(reveal.isHittable); reveal.tap()
        XCTAssertTrue(quote(app, 2).waitForExistence(timeout: 5)); XCTAssertTrue(quote(app, 2).label.contains("選択中"))
        XCTAssertEqual(app.textViews["ManualDialogueDocument"].value as? String, raw)
        XCTAssertEqual(try feedbackGeometry(app)["prepareCount"] as? Int, 1)
        screenshot(app, "feedback-reveal-selection")
        app.buttons["人物・声"].tap(); app.tables.staticTexts[firstName].tap(); app.buttons["名前を編集"].tap()
        let field = app.textFields["ManualDialoguePersonName"]; field.tap()
        let clear = field.buttons.firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 3)); clear.tap(); field.typeText("改名した人物")
        XCTAssertEqual(field.value as? String, "改名した人物")
        app.alerts.buttons["保存"].tap(); back(app)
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
        XCTAssertTrue(cards[0][0].contains("#1 エリザベート")); XCTAssertEqual(cards[0][1], "#2 アンリ王子"); XCTAssertEqual(cards[0][2], "詳細 ▸")
        let colors = try XCTUnwrap(initial["colors"] as? [[String: Any]])
        XCTAssertNotEqual(colors[7]["fill"] as? String, initial["editorBackground"] as? String)
        for c in colors { XCTAssertGreaterThanOrEqual(c["contrast"] as? Double ?? 0, 4.5) }
        let raw = try XCTUnwrap(app.textViews["ManualDialogueDocument"].value as? String)
        quote(app,0).tap(); quote(app,1).tap()
        try feedbackCapture(app,"review-two-names")
        let q = quote(app,0)
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: q.frame.midY)).tap()
        let table = app.tables["ManualDialogueLabels"]; XCTAssertTrue(table.waitForExistence(timeout: 5))
        XCTAssertTrue(table.cells["ManualDialogueLabel-0"].label.contains("エリザベート・フォン・ローゼンベルク"))
        XCTAssertTrue(table.cells["ManualDialogueLabel-1"].label.contains("アンリ王子"))
        app.buttons["本文へ戻る"].tap()
        app.buttons["ManualDialogueClearSelection"].tap(); quote(app,1).tap()
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["解除（未割り当てに戻す）"].tap()
        let mixed = try feedbackGeometry(app), mixedCards = try XCTUnwrap(mixed["gutterLines"] as? [[String]])
        XCTAssertTrue(mixedCards[0][0].contains("エリザベート")); XCTAssertTrue(mixedCards[0][1].contains("未割当"))
        XCTAssertEqual(mixed["prepareCount"] as? Int, 1)
        XCTAssertEqual(app.textViews["ManualDialogueDocument"].value as? String, raw)
        XCTAssertEqual(mixed["storedReaderBackground"] as? String, "0.0000/0.0000/0.0000")
        screenshot(app,"review-mixed-unassigned")
        app.terminate()
        app.launchArguments = ["-ManualDialogueUITesting", "-ManualDialogueUITestingReset", "-ManualDialogueUITestingFeedback", "-ManualDialogueUITestingTabs", "-ManualDialogueUITestingBlackReader", "-UITestingAllowRotation"]
        app.launch(); XCTAssertTrue(quote(app,0).waitForExistence(timeout: 20))
        let overflow = try XCTUnwrap(try feedbackGeometry(app)["gutterLines"] as? [[String]])
        XCTAssertEqual(overflow[0].count,3); XCTAssertTrue(overflow[0][2].contains("ほか")); XCTAssertTrue(overflow[0][2].contains("全文"))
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
        app.buttons["セリフの割り当て一覧"].tap(); XCTAssertTrue(app.buttons["ManualDialogueReselectRecent"].isEnabled)
        app.buttons["ManualDialogueReselectRecent"].tap()
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（1）")
        XCTAssertTrue(quote(app,2).label.contains("。選択中")); XCTAssertTrue(quote(app,0).label.contains("。未選択"))
        XCTAssertTrue(quote(app,2).label.contains("通常会話音声"), "Reselect changes selection only")
        screenshot(app,"interaction-reselected-target")
        app.buttons["ManualDialogueAssign"].tap(); app.buttons["人物: エリザベート・フォン・ローゼンベルク"].tap()
        XCTAssertTrue(quote(app,2).label.contains("人物: エリザベート")); XCTAssertTrue(quote(app,0).label.contains("通常会話音声")); XCTAssertTrue(quote(app,1).label.contains("通常会話音声"))
        XCTAssertFalse(app.buttons["ManualDialogueAssign"].isEnabled); try unchangedColors()
        quote(app,0).tap(); quote(app,1).tap(); app.buttons["ManualDialogueAssign"].tap(); cancelFeedbackSheet(app)
        XCTAssertEqual(app.buttons["ManualDialogueAssign"].label,"割り当て（2）")
        XCTAssertTrue(quote(app,0).label.contains("通常会話音声")); try unchangedColors()
        app.buttons["ManualDialogueClearSelection"].tap()
        app.buttons["次ページ"].tap()
        expectation(for: NSPredicate(format:"label CONTAINS 'ページを切り替えました'"), evaluatedWith: quote(app,0)); waitForExpectations(timeout:5)
        app.buttons["セリフの割り当て一覧"].tap(); XCTAssertFalse(app.buttons["ManualDialogueReselectRecent"].isEnabled); app.buttons["本文へ戻る"].tap()
        app.buttons["前ページ"].tap()
        expectation(for: NSPredicate(format:"label CONTAINS '通常会話音声'"), evaluatedWith: quote(app,0)); waitForExpectations(timeout:5)
        app.buttons["セリフの割り当て一覧"].tap(); app.buttons["ManualDialogueReselectRecent"].tap()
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
        app.buttons["セリフの割り当て一覧"].tap(); XCTAssertFalse(app.buttons["ManualDialogueReselectRecent"].isEnabled)
        screenshot(app,"interaction-save-failure-keeps-selection")
    }
}


extension ManualDialogueUITests {
    func testReaderButtonsNormalAndWebTopBottomOverflow() throws {
        continueAfterFailure = false
        for web in [false,true] {
            for overflow in [false,true] {
                let app = XCUIApplication()
                app.launchArguments = ["-ManualDialogueUITesting","-ManualDialogueUITestingReset","-ManualDialogueUITestingReader"]
                if web { app.launchArguments.append("-ManualDialogueUITestingReaderWeb") }
                if overflow { app.launchArguments.append("-ManualDialogueUITestingReaderOverflow") }
                app.launch()
                let label = "セリフに話者を割り当てる"
                for bottom in [false,true] {
                    if overflow {
                        let more = app.buttons.matching(NSPredicate(format:"label == %@",NSLocalizedString("SpeechViewController_moreButton_AccessibilityLabel",comment:"")))
                        // App and runner localization can differ; production's existing More label is Japanese here.
                        let menus = app.buttons.matching(NSPredicate(format:"label CONTAINS '隠れたメニュー'"))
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
