//
//  SpeakerTest.swift
//  NovelSpeakerTests
//
//  Created by 飯村卓司 on 2020/01/10.
//  Copyright © 2020 IIMURA Takuji. All rights reserved.
//

import XCTest
import UIKit
import WebKit
import AVFoundation
import RealmSwift
import Eureka
@testable import NovelSpeaker

class SpeakerTest: XCTestCase {
    var speaker = SpeechBlockSpeaker()

    override func setUp() {
        // Put setup code here. This method is called before the invocation of each test method in the class.
        speaker = SpeechBlockSpeaker()
    }

    override func tearDown() {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    func testStopSpeechHandlerRunsEvenWhenSynthesizerDoesNotSendCancelCallback() {
        let exp = expectation(description: "stop handler should run without synthesizer callback")
        speaker.m_IsSpeaking = true

        speaker.StopSpeech {
            exp.fulfill()
        }

        wait(for: [exp], timeout: 1.2)
    }

    func testStopSpeechHandlerRunsOnlyOnceWhenCancelCallbackArrivesBeforeFallback() {
        let exp = expectation(description: "stop handler should run once")
        exp.expectedFulfillmentCount = 1
        exp.assertForOverFulfill = true
        speaker.m_IsSpeaking = true

        speaker.StopSpeech {
            exp.fulfill()
        }
        speaker.finishSpeak(isCancel: true, speechString: "")

        wait(for: [exp], timeout: 1.2)
    }

    func testCarAudioIsExternalPlaybackRoute() {
        XCTAssertTrue(StorySpeaker.isExternalPlaybackRoute(portTypes: [.carAudio]))
    }

}

class UpperButtonBarLayoutTest: XCTestCase {
    @MainActor func testReaderUsesCompactBackTitleAndRestoresItOnExit() {
        let previous = UIViewController()
        previous.navigationItem.backButtonDisplayMode = .generic
        let reader = UIViewController()
        let navigation = UINavigationController(rootViewController: previous)
        navigation.pushViewController(reader, animated: false)
        let bar = NovelSpeakerUtility.UpperButtonBarLayout.ReaderBar()
        bar.configureCompactBackButton(for: reader)
        bar.configureCompactBackButton(for: reader)
        XCTAssertEqual(previous.navigationItem.backButtonDisplayMode, .minimal)
        bar.restoreBackButtonDisplay()
        XCTAssertEqual(previous.navigationItem.backButtonDisplayMode, .generic)
    }

    @MainActor func testReaderLeavesCustomBackItemAlone() {
        let previous = UIViewController()
        let custom = UIBarButtonItem(title: "Return", style: .plain, target: nil, action: nil)
        previous.navigationItem.backBarButtonItem = custom
        let reader = UIViewController()
        let navigation = UINavigationController(rootViewController: previous)
        navigation.pushViewController(reader, animated: false)
        let bar = NovelSpeakerUtility.UpperButtonBarLayout.ReaderBar()
        bar.configureCompactBackButton(for: reader)
        XCTAssertEqual(previous.navigationItem.backButtonDisplayMode, .default)
        bar.restoreBackButtonDisplay()
        XCTAssertTrue(previous.navigationItem.backBarButtonItem === custom)
    }
}

// 青空文庫HTMLのルビ変換で閉じ <rp>）</rp> の「）」が残らないことの回帰テスト。
class RubyTagConvertTest: XCTestCase {
    // 青空文庫形式(rb + 開き/閉じ rp + rt)。閉じ rp の「）」が残っていた不具合の再現。
    func testAozoraRubyClosingRpRemoved() {
        let html = "<ruby><rb>親譲</rb><rp>（</rp><rt>おやゆず</rt><rp>）</rp></ruby>りの"
        let result = NiftyUtility.ConvertRubyTagToVerticalBarRubyText(htmlString: html)
        XCTAssertEqual(result, "|親譲(おやゆず)りの", "閉じ <rp>）</rp> の「）」が残らないこと")
    }

    // rb 無し・開き/閉じ rp 付きのルビも「）」が残らないこと。
    func testRubyWithoutRbClosingRpRemoved() {
        let html = "<ruby>無鉄砲<rp>（</rp><rt>むてっぽう</rt><rp>）</rp></ruby>"
        let result = NiftyUtility.ConvertRubyTagToVerticalBarRubyText(htmlString: html)
        XCTAssertEqual(result, "|無鉄砲(むてっぽう)", "rb 無しでも閉じ rp が残らないこと")
    }

    // rp を持たない素朴なルビは従来通り変換できること(退行防止)。
    func testSimpleRubyStillWorks() {
        let html = "<ruby>漢字<rt>かんじ</rt></ruby>"
        let result = NiftyUtility.ConvertRubyTagToVerticalBarRubyText(htmlString: html)
        XCTAssertEqual(result, "|漢字(かんじ)", "rp 無しの素朴なルビも変換できること")
    }
}

// 実際のテーマ適用・復帰処理を検証。読み込み/読み上げの副作用のみ除く。
private class ThemeTestSpeechController: SpeechViewController {
    override func loadView() {
        view = UIView()
        let text = UITextView(); view.addSubview(text); textView = text
        let previous = UIButton(); view.addSubview(previous); previousChapterButton = previous
        let next = UIButton(); view.addSubview(next); nextChapterButton = next
        let slider = UISlider(); view.addSubview(slider); chapterSlider = slider
        let label = UILabel(); view.addSubview(label); chapterPositionLabel = label
    }
    override func viewDidLoad() {}
    override func viewWillAppear(_ animated: Bool) {}
    override func viewDidAppear(_ animated: Bool) {}
    override func viewWillDisappear(_ animated: Bool) {}
    override func viewDidDisappear(_ animated: Bool) {}
}
private class ThemeTestWebController: WebSpeechViewController {
    override func loadView() { view = UIView() }
    override func viewDidLoad() {}
    override func viewWillAppear(_ animated: Bool) {}
    override func viewDidAppear(_ animated: Bool) {}
    override func viewWillDisappear(_ animated: Bool) {}
    override func viewDidDisappear(_ animated: Bool) {}
}
class TabBarThemeRegressionTest: XCTestCase {
    func testReaderThemeAndRestoreInLightAndDark() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            for reader in [ThemeTestSpeechController(), ThemeTestWebController()] as [UIViewController] {
                reader.loadViewIfNeeded()
                let nav = UINavigationController(rootViewController: reader)
                let tabs = UITabBarController(); tabs.viewControllers = [nav]
                tabs.overrideUserInterfaceStyle = style
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = tabs; window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                for background in [UIColor.white, .black, UIColor(red: 0.24, green: 0.12, blue: 0.4, alpha: 1)] {
                    if let text = reader as? SpeechViewController {
                        text.applyThemeColor(backgroundColor: background, foregroundColor: .yellow, indicatorStyle: .white, barStyle: .black)
                        let expectedTextView = UITextView(); expectedTextView.backgroundColor = background
                        XCTAssertEqual(text.textView.backgroundColor, expectedTextView.backgroundColor)
                        XCTAssertEqual(text.textView.textColor, .yellow)
                    } else if let web = reader as? WebSpeechViewController {
                        web.applyThemeColor(backgroundColor: background, foregroundColor: .yellow, indicatorStyle: .white, barStyle: .black)
                    }
                    XCTAssertEqual(reader.view.backgroundColor, background)
                    XCTAssertEqual(tabs.tabBar.barTintColor, background)
                    XCTAssertEqual(tabs.tabBar.backgroundColor?.cgColor.alpha, 0)
                    XCTAssertFalse(tabs.tabBar.isHidden)
                    XCTAssertEqual(nav.navigationBar.standardAppearance.backgroundColor, background)
                    XCTAssertEqual(nav.navigationBar.scrollEdgeAppearance?.backgroundColor, background)
                }
                if let text = reader as? SpeechViewController { text.resumeTheme() }
                if let web = reader as? WebSpeechViewController { web.resumeTheme() }
                XCTAssertEqual(reader.view.backgroundColor, .systemBackground)
                XCTAssertEqual(tabs.tabBar.barTintColor, .systemBackground)
                XCTAssertEqual(tabs.tabBar.backgroundColor?.cgColor.alpha, 0)
                XCTAssertFalse(tabs.tabBar.isHidden)
            }
        }
    }
}

private final class BottomControlsTestWebController: WebSpeechViewController {
    override func loadView() {
        view = UIView(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        createUIComponents(webView: CustomWKWebView(frame: .zero, configuration: WKWebViewConfiguration()))
    }
    override func viewDidLoad() {}
    override func viewWillAppear(_ animated: Bool) {}
    override func viewDidAppear(_ animated: Bool) {}
    override func viewWillDisappear(_ animated: Bool) {}
    override func viewDidDisappear(_ animated: Bool) {}
    override func viewDidLayoutSubviews() {}
}

final class WebReaderBottomControlsTest: XCTestCase {
    func testFullscreenHidesBottomBarAndReplacementUntilRestored() {
        let reader = BottomControlsTestWebController()
        reader.loadViewIfNeeded()
        let bar = SpeechViewBottomButtonBar()
        reader.view.addSubview(bar)
        reader.bottomButtonBar = bar
        reader.hideTopAndDownComponents(animated: false)
        XCTAssertTrue(bar.isHidden)
        XCTAssertTrue(reader.isReaderInterfaceHidden)
        let replacement = SpeechViewBottomButtonBar()
        reader.view.addSubview(replacement)
        reader.bottomButtonBar = replacement
        XCTAssertTrue(replacement.isHidden, "再生成したバーも全画面状態を維持する")
        reader.displayTopAndDownComponents(animated: false)
        XCTAssertFalse(replacement.isHidden)
        XCTAssertFalse(reader.isReaderInterfaceHidden)
    }

    func testEnabledVoicevoxButtonIsCreatedForBothLocationsAndOffIsRespected() {
        let reader = BottomControlsTestWebController()
        for bottom in [true, false] {
            let enabled = reader.createSpeechViewButtonArray(novelID: "test", novelType: .UserCreated, aliveButtonSettings: [SpeechViewButtonSetting(type: .voicevoxCacheGeneration, isOn: true)], buttonSize: 28, isForBottomBar: bottom)
            XCTAssertEqual(enabled.count, 1)
            XCTAssertNotNil(enabled.first?.image(for: .normal))
            XCTAssertEqual(enabled.first?.actions(forTarget: reader, forControlEvent: .touchUpInside), ["voicevoxCacheGenerationButtonClicked:"])
            let disabled = reader.createSpeechViewButtonArray(novelID: "test", novelType: .UserCreated, aliveButtonSettings: [SpeechViewButtonSetting(type: .voicevoxCacheGeneration, isOn: false)], buttonSize: 28, isForBottomBar: bottom)
            XCTAssertTrue(disabled.isEmpty)
        }
    }
}

private final class RequiredSettingsTestController: SettingsViewController {
    var testRealm: Realm!
    override func loadView() { view = UIView() }
    override func viewDidLoad() {}
    override func requiredSettingsStatusForUI() -> NovelSpeakerUtility.RequiredSettingsStatus {
        NovelSpeakerUtility.requiredSettingsStatus(realm: testRealm)
    }
}

final class RequiredSettingsRepairTest: XCTestCase {
    private func makeRealm() throws -> Realm {
        try Realm(configuration: Realm.Configuration(inMemoryIdentifier: UUID().uuidString))
    }

    private func addState(_ realm: Realm, display: String = "missing-display", speaker: String = "voice") throws -> RealmGlobalState {
        let state = RealmGlobalState()
        state.defaultDisplaySettingID = display
        state.defaultSpeakerID = speaker
        try realm.write { realm.add(state) }
        return state
    }

    private func addSpeaker(_ realm: Realm, name: String = "voice") throws -> RealmSpeakerSetting {
        let setting = RealmSpeakerSetting()
        setting.name = name
        setting.type = "VOICEVOX"
        setting.voiceIdentifier = "47"
        setting.rate = 0.73
        try realm.write { realm.add(setting) }
        return setting
    }

    private func addDisplay(_ realm: Realm, name: String) throws -> RealmDisplaySetting {
        let setting = RealmDisplaySetting()
        setting.name = name
        setting.textSizeValue = 79
        setting.fontID = "preserve-font"
        setting.lineSpacing = 12
        setting.viewType = .webViewVertical
        try realm.write { realm.add(setting) }
        return setting
    }

    func testObservedAirLocalStateIsRepairedWithoutOptionalSeeding() throws {
        let realm = try makeRealm()
        let state = try addState(realm)
        let speaker = try addSpeaker(realm)
        // Airの観測: global有効、非空ID、display active/deleted共に0、旧health=true。
        XCTAssertFalse(state.isDeleted)
        XCTAssertFalse(state.defaultDisplaySettingID.isEmpty)
        XCTAssertEqual(realm.objects(RealmDisplaySetting.self).count, 0)
        XCTAssertTrue(NovelSpeakerUtility.CheckDefaultSettingsAlive(realm: realm))
        XCTAssertNil(state.defaultDisplaySettingWith(realm: realm))
        let result = try NovelSpeakerUtility.repairRequiredSettingsAtLaunch(realm: realm, isCloud: false)
        XCTAssertEqual(result.createdRecords, 1)
        XCTAssertEqual(result.updatedReferences, 1)
        XCTAssertEqual(NovelSpeakerUtility.requiredSettingsStatus(realm: realm), .ready)
        XCTAssertEqual(realm.objects(RealmDisplaySetting.self).count, 1)
        XCTAssertEqual(speaker.type, "VOICEVOX")
        XCTAssertEqual(speaker.voiceIdentifier, "47")
        XCTAssertEqual(speaker.rate, 0.73)
        XCTAssertTrue(state.webImportBookmarkArray.isEmpty)
        XCTAssertTrue(state.autoSplitStringList.isEmpty)
        XCTAssertTrue(realm.objects(RealmSpeechSectionConfig.self).isEmpty)
        XCTAssertTrue(realm.objects(RealmSpeechWaitConfig.self).isEmpty)
        XCTAssertTrue(realm.objects(RealmSpeechModSetting.self).isEmpty)
        XCTAssertFalse(try NovelSpeakerUtility.repairRequiredSettings(realm: realm).changed)
    }

    func testValidReferencesAndValuesStayUnchangedEvenWithEarlierNames() throws {
        let realm = try makeRealm()
        let state = try addState(realm, display: "z-display", speaker: "z-voice")
        let display = try addDisplay(realm, name: "z-display")
        let speaker = try addSpeaker(realm, name: "z-voice")
        _ = try addDisplay(realm, name: "a-display")
        _ = try addSpeaker(realm, name: "a-voice")
        let date = display.createdDate
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertFalse(result.changed)
        XCTAssertEqual(state.defaultDisplaySettingID, "z-display")
        XCTAssertEqual(state.defaultSpeakerID, "z-voice")
        XCTAssertEqual(display.textSizeValue, 79)
        XCTAssertEqual(display.fontID, "preserve-font")
        XCTAssertEqual(display.lineSpacing, 12)
        XCTAssertEqual(display.viewType, .webViewVertical)
        XCTAssertEqual(display.createdDate, date)
        XCTAssertEqual(speaker.type, "VOICEVOX")
        XCTAssertEqual(speaker.voiceIdentifier, "47")
        XCTAssertEqual(realm.objects(RealmDisplaySetting.self).count, 2)
        XCTAssertEqual(realm.objects(RealmSpeakerSetting.self).count, 2)
    }

    func testMissingReferencesChooseNameAscendingWithoutIncreasingCount() throws {
        let realm = try makeRealm()
        let state = try addState(realm, speaker: "missing-voice")
        _ = try addDisplay(realm, name: "z-display")
        let chosenDisplay = try addDisplay(realm, name: "a-display")
        _ = try addSpeaker(realm, name: "z-voice")
        let chosenSpeaker = try addSpeaker(realm, name: "a-voice")
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertEqual(result.createdRecords, 0)
        XCTAssertEqual(result.updatedReferences, 2)
        XCTAssertEqual(state.defaultDisplaySettingID, chosenDisplay.name)
        XCTAssertEqual(state.defaultSpeakerID, chosenSpeaker.name)
        XCTAssertEqual(chosenDisplay.textSizeValue, 79)
        XCTAssertEqual(chosenSpeaker.type, "VOICEVOX")
        XCTAssertEqual(realm.objects(RealmDisplaySetting.self).count, 2)
        XCTAssertEqual(realm.objects(RealmSpeakerSetting.self).count, 2)
        XCTAssertFalse(try NovelSpeakerUtility.repairRequiredSettings(realm: realm).changed)
    }

    func testMissingGlobalAdoptsOnlyExistingSettingsWithoutReplacingThem() throws {
        let realm = try makeRealm()
        let display = try addDisplay(realm, name: "only-display")
        let speaker = try addSpeaker(realm, name: "only-voice")
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        let state = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: realm))
        XCTAssertEqual(result.createdRecords, 1)
        XCTAssertEqual(state.defaultDisplaySettingID, display.name)
        XCTAssertEqual(state.defaultSpeakerID, speaker.name)
        XCTAssertEqual(display.fontID, "preserve-font")
        XCTAssertEqual(speaker.voiceIdentifier, "47")
        XCTAssertEqual(realm.objects(RealmDisplaySetting.self).count, 1)
        XCTAssertEqual(realm.objects(RealmSpeakerSetting.self).count, 1)
    }

    func testZeroSettingsCreatesOneEachAndSetsReferences() throws {
        let realm = try makeRealm()
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertEqual(result.createdRecords, 3)
        XCTAssertEqual(result.updatedReferences, 2)
        XCTAssertEqual(realm.objects(RealmGlobalState.self).count, 1)
        XCTAssertEqual(realm.objects(RealmDisplaySetting.self).count, 1)
        XCTAssertEqual(realm.objects(RealmSpeakerSetting.self).count, 1)
        XCTAssertEqual(NovelSpeakerUtility.requiredSettingsStatus(realm: realm), .ready)
        XCTAssertFalse(try NovelSpeakerUtility.repairRequiredSettings(realm: realm).changed)
    }

    func testEmptyReferencesSelectExistingRatherThanAddStandards() throws {
        let realm = try makeRealm()
        let state = try addState(realm, display: "", speaker: "")
        _ = try addDisplay(realm, name: "user-display")
        _ = try addSpeaker(realm, name: "user-voice")
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertEqual(result.createdRecords, 0)
        XCTAssertEqual(state.defaultDisplaySettingID, "user-display")
        XCTAssertEqual(state.defaultSpeakerID, "user-voice")
    }

    func testDeletedReferencedRecordIsNotRevivedAndActiveOneIsAdopted() throws {
        let realm = try makeRealm()
        let state = try addState(realm, display: "deleted")
        let deleted = try addDisplay(realm, name: "deleted")
        try realm.write { deleted.isDeleted = true }
        _ = try addDisplay(realm, name: "active")
        _ = try addSpeaker(realm)
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertEqual(result.createdRecords, 0)
        XCTAssertEqual(state.defaultDisplaySettingID, "active")
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertEqual(deleted.textSizeValue, 79)
    }

    func testDeletedGlobalRequiresDecisionWithoutAnyChanges() throws {
        let realm = try makeRealm()
        let state = try addState(realm)
        try realm.write { state.isDeleted = true }
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertEqual(result.decisionKey, "RequiredSettingsRepair_DeletedGlobal")
        XCTAssertFalse(result.changed)
        XCTAssertTrue(state.isDeleted)
        XCTAssertTrue(realm.objects(RealmDisplaySetting.self).isEmpty)
        XCTAssertTrue(realm.objects(RealmSpeakerSetting.self).isEmpty)
    }

    func testDeletedStandardCollisionDoesNotOverwriteOrPartiallyCreate() throws {
        let realm = try makeRealm()
        let base = NSLocalizedString("CoreDataToRealmTool_DefaultSpeaker", comment: "標準")
        let deleted = try addSpeaker(realm, name: base)
        try realm.write { deleted.isDeleted = true }
        let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        XCTAssertEqual(result.decisionKey, "RequiredSettingsRepair_DeletedStandard")
        XCTAssertFalse(result.changed)
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertEqual(deleted.voiceIdentifier, "47")
        XCTAssertTrue(realm.objects(RealmGlobalState.self).isEmpty)
        XCTAssertTrue(realm.objects(RealmDisplaySetting.self).isEmpty)
    }

    func testCloudLaunchDoesNotRepairMissingData() throws {
        let realm = try makeRealm()
        let state = try addState(realm)
        _ = try addSpeaker(realm)
        XCTAssertFalse(try NovelSpeakerUtility.repairRequiredSettingsAtLaunch(realm: realm, isCloud: true).changed)
        XCTAssertEqual(state.defaultDisplaySettingID, "missing-display")
        XCTAssertTrue(realm.objects(RealmDisplaySetting.self).isEmpty)
    }

    func testRepairRowIsAvailableWithoutGlobalAndUpdatesDisabledState() throws {
        let realm = try makeRealm()
        let controller = RequiredSettingsTestController()
        controller.testRealm = realm
        let row = controller.makeRequiredSettingsRepairRow()
        controller.form +++ Section() <<< row
        row.evaluateDisabled()
        XCTAssertFalse(row.isDisabled)
        _ = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        controller.updateRequiredSettingsRepairRow()
        XCTAssertTrue(row.isDisabled)
        XCTAssertEqual(row.value, NSLocalizedString("RequiredSettingsRepair_NotNeeded", comment: ""))
        XCTAssertEqual(row.cell.textLabel?.text, NSLocalizedString("RequiredSettingsRepair_Title", comment: ""))
        XCTAssertEqual(row.cell.detailTextLabel?.text, NSLocalizedString("RequiredSettingsRepair_NotNeeded", comment: ""))
        XCTAssertTrue(row.cell.textLabel?.adjustsFontForContentSizeCategory == true)
        XCTAssertTrue(row.cell.detailTextLabel?.adjustsFontForContentSizeCategory == true)
        XCTAssertEqual(row.cell.detailTextLabel?.numberOfLines, 0)
        XCTAssertEqual(row.cell.textLabel?.textColor, UIColor.gray)
        let display = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm))
        try realm.write { realm.delete(display) }
        controller.updateRequiredSettingsRepairRow()
        XCTAssertFalse(row.isDisabled)
        XCTAssertNil(row.value)
        XCTAssertNil(row.cell.detailTextLabel?.text)
    }
}

final class SpeechCompletionWaitTest: XCTestCase {
    func testCompletionWaitsAndRunsOnce() {
        let waiter = SpeechCompletionWait()
        let done = expectation(description: "wait finished")
        let start = ProcessInfo.processInfo.systemUptime
        waiter.start(seconds: 0.03) {
            XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.03)
            XCTAssertFalse(waiter.isActive)
            done.fulfill()
        }
        XCTAssertTrue(waiter.isActive)
        wait(for: [done], timeout: 1)
    }
    func testCancelPreventsCompletion() {
        let waiter = SpeechCompletionWait()
        let unwanted = expectation(description: "cancelled completion")
        unwanted.isInverted = true
        waiter.start(seconds: 0.01) { unwanted.fulfill() }
        waiter.cancel()
        XCTAssertFalse(waiter.isActive)
        wait(for: [unwanted], timeout: 0.06)
    }
    func testPauseRetainsWaitUntilResume() {
        let waiter = SpeechCompletionWait()
        let done = expectation(description: "resumed completion")
        var resumedAt: TimeInterval = 0
        waiter.start(seconds: 0.03) {
            XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - resumedAt, 0.02)
            done.fulfill()
        }
        waiter.pause()
        XCTAssertTrue(waiter.isPaused)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            XCTAssertTrue(waiter.isActive)
            resumedAt = ProcessInfo.processInfo.systemUptime
            waiter.resume()
        }
        wait(for: [done], timeout: 1)
    }
    func testStandardTestTextPreservesCommaDelay() {
        let speaker = SpeechBlockSpeaker()
        let settings = StoryTextClassifier.ResolveSpeechWaitSettings(
            waitConfigList: [SpeechWaitConfig(targetText: "、", delayTimeInSec: 3.5)], useExperimentalWait: false)
        speaker.SetText(content: "ここに書いた文を、テストで読み上げます", withMoreSplitTargets: [],
            moreSplitMinimumLetterCount: Int.max, defaultSpeaker: SpeakerSetting(), sectionConfigList: [],
            waitConfigList: settings.waitConfigs, speechModArray: settings.mods)
        XCTAssertEqual(speaker.speechBlockArray.count, 2)
        XCTAssertEqual(speaker.speechBlockArray.first?.speechText, "ここに書いた文を、")
        XCTAssertEqual(speaker.speechBlockArray.first?.delay, 3.5)
        XCTAssertEqual(speaker.speechBlockArray.last?.delay, 0)
    }
    func testExperimentalTestTextUsesReplacement() {
        let speaker = SpeechBlockSpeaker()
        let settings = StoryTextClassifier.ResolveSpeechWaitSettings(
            waitConfigList: [SpeechWaitConfig(targetText: "、", delayTimeInSec: 0.1)], useExperimentalWait: true)
        speaker.SetText(content: "ここに書いた文を、テストで読み上げます", withMoreSplitTargets: [],
            moreSplitMinimumLetterCount: Int.max, defaultSpeaker: SpeakerSetting(), sectionConfigList: [],
            waitConfigList: settings.waitConfigs, speechModArray: settings.mods)
        XCTAssertEqual(speaker.speechText, "ここに書いた文を。_。テストで読み上げます")
        XCTAssertTrue(speaker.speechBlockArray.allSatisfy { $0.delay == 0 })
    }
}
