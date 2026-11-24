//
//  RealmSpeakerSettingDefaultValueTest.swift
//  NovelSpeakerTests
//
//  Realm のモデルの「既定値」に重い処理を書いてはいけない、という事のテスト。
//
//  Realm は保存済みのオブジェクトを取り出す時にも Swift の既定値初期化子を走らせるので、
//  既定値に重い処理を書くと **1件取り出すごとに** その処理が走る。
//
//  実機(iPhone)の計測では、話者設定がたった4件しか無いのに
//    realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND name = %@", ...).first
//  1回に118msかかっていた。voiceIdentifier の既定値 GuessBestVoiceIdentifier() が
//  AVSpeechSynthesisVoice.speechVoices() を呼んでおり、これが実機で100ms級だったため。
//  読み上げ設定の組み立てが1作品0.5秒かかっていた主因がこれだった。
//  (シミュレータは入っている音声が少なく速いので、母艦での計測では見えなかった)
//

import XCTest
import AVFoundation
import RealmSwift
import SSZipArchive
@testable import NovelSpeaker

class RealmSpeakerSettingDefaultValueTest: XCTestCase {

    // 既定の音声の判定は、何度呼んでも1回ぶんの手間で済む事。
    func testGuessBestVoiceIdentifierIsCached() {
        // 1回目で覚えるので、まず1回呼んでおく。
        let first = RealmSpeakerSetting.GuessBestVoiceIdentifier()

        let start = Date()
        for _ in 0..<1000 {
            XCTAssertEqual(RealmSpeakerSetting.GuessBestVoiceIdentifier(), first)
        }
        let elapsed = Date().timeIntervalSince(start)
        NSLog("NovelSpeaker.Benchmark: GuessBestVoiceIdentifier 1000回 = %.1f ms", elapsed * 1000)
        // 覚えていなければ speechVoices() が1000回走る事になる。
        // 実機では1回100ms級なので100秒かかる計算になり、桁で落ちる。
        XCTAssertLessThan(elapsed, 1.0, "既定の音声の判定が毎回やり直されている(オブジェクトを作る度に走る)")
    }

    // オブジェクトを沢山作っても、既定値の計算で待たされない事。
    func testCreatingManySpeakerSettingsIsFast() {
        _ = RealmSpeakerSetting.GuessBestVoiceIdentifier()
        let start = Date()
        for _ in 0..<1000 {
            _ = RealmSpeakerSetting()
        }
        let elapsed = Date().timeIntervalSince(start)
        NSLog("NovelSpeaker.Benchmark: RealmSpeakerSetting を1000個作る = %.1f ms", elapsed * 1000)
        XCTAssertLessThan(elapsed, 1.0, "話者設定を作るのが遅い(既定値に重い処理が入っている)")
    }

    // 覚えた値を捨てられる事。
    //
    // ことせかい を起動したまま「設定」アプリから音声をダウンロードされると、
    // 端末に入っている音声の一覧は変わる。しかもアプリ内で
    // 「話者が少ないなら設定アプリから追加してください」と案内しているので、
    // 追加した人にこそ反映されない、では困る。
    // 前面に戻ってきた時に捨てる作りにしてあるので、その口が効く事を確かめる。
    func testCachedBestVoiceIdentifierCanBeCleared() {
        let first = RealmSpeakerSetting.GuessBestVoiceIdentifier()
        RealmSpeakerSetting.ClearCachedBestVoiceIdentifier()
        // 捨てた後は計算し直す(音声の増減が無ければ同じ値になる)。
        XCTAssertEqual(RealmSpeakerSetting.GuessBestVoiceIdentifier(), first)
    }

    // 参考: 端末に入っている音声の一覧の取得そのものが、どれだけ掛かるか。
    // ここが遅い端末ほど、覚えておく効果が大きい。
    func testSpeechVoicesCostForReference() {
        let start = Date()
        _ = AVSpeechSynthesisVoice.speechVoices()
        NSLog("NovelSpeaker.Benchmark: AVSpeechSynthesisVoice.speechVoices() = %.1f ms",
              Date().timeIntervalSince(start) * 1000)
    }
}

// Release backport regressions use an isolated Realm, never the user's database.
final class ReleaseBackportTest: XCTestCase {
    private func withRealm(_ body: (Realm) throws -> Void) throws {
        let configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        let realm = try Realm(configuration: configuration)
        try realm.write { realm.add(RealmGlobalState()) }
        try RealmUtil.withTemporaryRealmForTesting(configuration: configuration) { try body(realm) }
    }
    private func assertColor(_ actual: UIColor?, _ expected: UIColor, file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else { return XCTFail("Missing color", file: file, line: line) }
        func rgba(_ color: UIColor) -> [CGFloat] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a); return [r,g,b,a]
        }
        for (a,e) in zip(rgba(actual),rgba(expected)) { XCTAssertEqual(a,e,accuracy:0.00001,file:file,line:line) }
    }
    func testCanonicalBackupColorsAndMenuRestoreThroughBothVersions() throws {
        try withRealm { realm in
            let state = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: realm))
            let colors: [String:Any] = ["foreground":["red":0.1,"green":0.2,"blue":0.3,"alpha":0.8],"background":["red":0.7,"green":0.6,"blue":0.5,"alpha":0.9]]
            for version21 in [false,true] {
                for flag in [false,true] {
                    try realm.write { state.foregroundColor = .magenta; state.backgroundColor = .green; state.isMenuItemIsAddNovelSpeakerItemsOnly = !flag }
                    let data: NSDictionary = ["misc_settings":["readingDisplayColor":colors,"isMenuItemIsAddSpeechModSettingOnly":flag]]
                    if version21 { XCTAssertTrue(NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary:data,progressUpdate:{_ in},extractedDirectory:nil)) }
                    else { XCTAssertTrue(NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary:data,progressUpdate:{_ in},extractedDirectory:nil)) }
                    realm.refresh()
                    assertColor(state.foregroundColor,UIColor(red:0.1,green:0.2,blue:0.3,alpha:0.8))
                    assertColor(state.backgroundColor,UIColor(red:0.7,green:0.6,blue:0.5,alpha:0.9))
                    XCTAssertEqual(state.isMenuItemIsAddNovelSpeakerItemsOnly,flag)
                }
            }
        }
    }
    @MainActor private func drain() {
        let done=expectation(description:"main queue drained")
        DispatchQueue.main.async { DispatchQueue.main.async { done.fulfill() } }
        wait(for:[done],timeout:5)
    }
    private final class NormalReader: SpeechViewController {
        override func viewDidLoad() { view.backgroundColor = .white }
        override func viewWillAppear(_ animated: Bool) {}
        override func viewDidAppear(_ animated: Bool) {}
        override func viewWillDisappear(_ animated: Bool) {}
        override func viewDidLayoutSubviews() {}
    }
    private final class WebReader: WebSpeechViewController {
        override func viewDidLoad() { view.backgroundColor = .white }
        override func viewWillAppear(_ animated: Bool) {}
        override func viewDidAppear(_ animated: Bool) {}
        override func viewWillDisappear(_ animated: Bool) {}
        override func viewDidLayoutSubviews() {}
    }
    @MainActor private func mounted(_ controller: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window=UIWindow(windowScene:scene)
        window.rootViewController=UINavigationController(rootViewController:controller)
        window.makeKeyAndVisible(); window.layoutIfNeeded(); drain()
        return window
    }
    @MainActor func testNormalUnchangedToolbarKeepsMountedReferences() throws {
        try withRealm { _ in
            let reader=NormalReader(); let window=try mounted(reader)
            window.rootViewController=UINavigationController(rootViewController:reader); window.layoutIfNeeded();drain()
            defer { window.isHidden=true;window.rootViewController=nil }
            let settings=[SpeechViewButtonSetting(type:.skipBackward,isOn:true),SpeechViewButtonSetting(type:.skipForward,isOn:true),SpeechViewButtonSetting(type:.speechStop,isOn:true)]
            reader.assignUpperButtons(novelID:"backport",novelType:.URL,aliveButtonSettings:settings);drain()
            let backward=try XCTUnwrap(reader.skipBackwardButtonItem), forward=try XCTUnwrap(reader.skipForwardButtonItem)
            let root=try XCTUnwrap(NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for:reader.navigationItem))
            let actualActions = root.subviews.flatMap { $0.subviews }.compactMap { $0 as? UIButton }.flatMap { $0.menu?.children.compactMap { $0 as? UIAction } ?? [] }
            XCTAssertTrue(actualActions.contains { $0.identifier.rawValue == "ReaderSkipBackward" })
            XCTAssertTrue(actualActions.contains { $0.identifier.rawValue == "ReaderSkipForward" })
            XCTAssertTrue(actualActions.contains { $0.identifier.rawValue == "reader.playback" })
            reader.currentUpperButtonBarLayoutSignature=nil
            reader.isUpperRightButtonsChanged=true
            reader.assignUpperButtons(novelID:"backport",novelType:.URL,aliveButtonSettings:settings);drain()
            XCTAssertTrue(root === NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for:reader.navigationItem))
            XCTAssertTrue(backward === reader.skipBackwardButtonItem,"state updates must target mounted buttons")
            XCTAssertTrue(forward === reader.skipForwardButtonItem)
        }
    }
    @MainActor func testWebUnchangedToolbarKeepsMountedReferences() throws {
        try withRealm { _ in
            let reader=WebReader(); let window=try mounted(reader)
            window.rootViewController=UINavigationController(rootViewController:reader);window.layoutIfNeeded();drain()
            defer { window.isHidden=true;window.rootViewController=nil }
            let settings=[SpeechViewButtonSetting(type:.skipBackward,isOn:true),SpeechViewButtonSetting(type:.skipForward,isOn:true),SpeechViewButtonSetting(type:.speechStop,isOn:true)]
            reader.assignUpperButtons(novelID:"backport",novelType:.URL,aliveButtonSettings:settings);drain()
            let backward=try XCTUnwrap(reader.skipBackwardButtonItem), forward=try XCTUnwrap(reader.skipForwardButtonItem)
            let root=try XCTUnwrap(NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for:reader.navigationItem))
            let actualActions = root.subviews.flatMap { $0.subviews }.compactMap { $0 as? UIButton }.flatMap { $0.menu?.children.compactMap { $0 as? UIAction } ?? [] }
            XCTAssertTrue(actualActions.contains { $0.identifier.rawValue == "ReaderSkipBackward" })
            XCTAssertTrue(actualActions.contains { $0.identifier.rawValue == "ReaderSkipForward" })
            XCTAssertTrue(actualActions.contains { $0.identifier.rawValue == "reader.playback" })
            reader.currentUpperButtonBarLayoutSignature=nil
            reader.isUpperRightButtonsChanged=true
            reader.assignUpperButtons(novelID:"backport",novelType:.URL,aliveButtonSettings:settings);drain()
            XCTAssertTrue(root === NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for:reader.navigationItem))
            XCTAssertTrue(backward === reader.skipBackwardButtonItem)
            XCTAssertTrue(forward === reader.skipForwardButtonItem)
        }
    }
    @MainActor func testNormalStopUpdatesBottomButtons() throws {
        try withRealm { _ in
            let reader=NormalReader(), backward=UIButton(), forward=UIButton()
            reader.bottomSkipBackwardButton=backward;reader.bottomSkipForwardButton=forward
            reader.storySpeakerStopSpeechEvent(storyID:"");drain()
            XCTAssertFalse(backward.isEnabled);XCTAssertFalse(forward.isEnabled)
        }
    }
    @MainActor func testWebStopUpdatesBottomButtons() throws {
        try withRealm { _ in
            let reader=WebReader(), backward=UIButton(), forward=UIButton()
            reader.bottomSkipBackwardButton=backward;reader.bottomSkipForwardButton=forward
            reader.storySpeakerStopSpeechEvent(storyID:"");drain()
            XCTAssertFalse(backward.isEnabled);XCTAssertFalse(forward.isEnabled)
        }
    }
}

extension ReleaseBackportTest {
    func testBackupAliasesPrecedenceInvalidAndAbsentValues() throws {
        try withRealm { realm in
            let state=try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm:realm))
            let red:[String:Any] = ["red":1.0,"green":0.0,"blue":0.0,"alpha":0.75]
            let blue:[String:Any] = ["red":0.0,"green":0.0,"blue":1.0,"alpha":0.5]
            func apply(_ data:[String:Any]) { NovelSpeakerUtility.RestoreGlobalState_V_2_0_0(dic:data as NSDictionary,progressUpdate:{_ in});realm.refresh() }
            for flag in [false,true] {
                apply(["readingDisplayColor":["foregroundColor":red,"backgroundColor":blue],"isMenuItemIsAddNovelSpeakerItemsOnly":flag])
                assertColor(state.foregroundColor,UIColor(red:1,green:0,blue:0,alpha:0.75));assertColor(state.backgroundColor,UIColor(red:0,green:0,blue:1,alpha:0.5));XCTAssertEqual(state.isMenuItemIsAddNovelSpeakerItemsOnly,flag)
            }
            apply(["readingDisplayColor":["foreground":blue,"foregroundColor":red,"background":red,"backgroundColor":blue],"isMenuItemIsAddSpeechModSettingOnly":false,"isMenuItemIsAddNovelSpeakerItemsOnly":true])
            for invalid in [NSNull(),"bad",["red":true,"green":0,"blue":0,"alpha":1],["red":2.0,"green":0,"blue":0,"alpha":1],["red":Double.nan,"green":0,"blue":0,"alpha":1],["red":1,"green":0,"blue":0]] as [Any] {
                apply(["readingDisplayColor":["foreground":invalid,"foregroundColor":red,"background":invalid,"backgroundColor":blue],"isMenuItemIsAddSpeechModSettingOnly":"true","isMenuItemIsAddNovelSpeakerItemsOnly":true])
                assertColor(state.foregroundColor,UIColor(red:0,green:0,blue:1,alpha:0.5));assertColor(state.backgroundColor,UIColor(red:1,green:0,blue:0,alpha:0.75));XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly)
            }
            for invalid in [NSNull(),2,0.5,[true]] as [Any] { apply(["isMenuItemIsAddSpeechModSettingOnly":invalid]);XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly) }
            apply([:]);assertColor(state.foregroundColor,UIColor(red:0,green:0,blue:1,alpha:0.5));XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        }
    }
    func testProductionBackupZIPRoundTripRestoresExportedSpelling() throws {
        try withRealm { realm in
            _ = try NovelSpeakerUtility.repairRequiredSettings(realm:realm)
            let state=try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm:realm))
            try realm.write { state.foregroundColor = .red;state.backgroundColor = .blue;state.isMenuItemIsAddNovelSpeakerItemsOnly=true }
            let zip=try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(forNovelIDArray:[],forStorySaveNovelIDArray:[],progress:nil))
            let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:zip);try? FileManager.default.removeItem(at:directory) }
            XCTAssertTrue(SSZipArchive.unzipFile(atPath:zip.path,toDestination:directory.path))
            let json=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:directory.appendingPathComponent("backup_data.json"))) as? [String:Any])
            let misc=try XCTUnwrap(json["misc_settings"] as? [String:Any]), colors=try XCTUnwrap(misc["readingDisplayColor"] as? [String:Any])
            XCTAssertNotNil(colors["foreground"]);XCTAssertNotNil(colors["background"]);XCTAssertNil(colors["foregroundColor"])
            XCTAssertNotNil(misc["isMenuItemIsAddSpeechModSettingOnly"]);XCTAssertNil(misc["isMenuItemIsAddNovelSpeakerItemsOnly"])
            try realm.write { state.foregroundColor = .green;state.backgroundColor = .magenta;state.isMenuItemIsAddNovelSpeakerItemsOnly=false }
            XCTAssertTrue(NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary:["misc_settings":["readingDisplayColor":colors,"isMenuItemIsAddSpeechModSettingOnly":misc["isMenuItemIsAddSpeechModSettingOnly"]!]] as NSDictionary,progressUpdate:{_ in},extractedDirectory:directory))
            realm.refresh();assertColor(state.foregroundColor,.red);assertColor(state.backgroundColor,.blue);XCTAssertTrue(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        }
    }
    @MainActor func testPlaybackStateUpdatesVisibleAndOverflowControlsInBothReaders() throws {
        try withRealm { _ in
            for web in [false,true] {
                let normal=NormalReader(), html=WebReader()
                let reader:UIViewController = web ? html : normal
                let window=try mounted(reader)
                defer { window.isHidden=true;window.rootViewController=nil }
                let backward=UIButton(),forward=UIButton(),play=UIButton(),bottomBack=UIButton(),bottomForward=UIButton(),bottomPlay=UIButton()
                backward.accessibilityIdentifier="ReaderSkipBackward";forward.accessibilityIdentifier="ReaderSkipForward"
                bottomBack.accessibilityIdentifier="ReaderSkipBackward";bottomForward.accessibilityIdentifier="ReaderSkipForward"
                bottomBack.accessibilityLabel="Back";bottomForward.accessibilityLabel="Forward"
                let more=UIButton();more.menu=UIMenu(children:[UIAction(title:"Back",identifier:.init("ReaderSkipBackward"),attributes:.disabled){_ in},UIAction(title:"Forward",identifier:.init("ReaderSkipForward"),attributes:.disabled){_ in},UIAction(title:"Play",identifier:.init("reader.playback")){_ in}])
                let root=UIView();root.addSubview(more);reader.navigationItem.rightBarButtonItem=UIBarButtonItem(customView:root)
                let parent=UIView(frame:CGRect(x:0,y:0,width:160,height:60)),bottom=SpeechViewBottomButtonBar(frame:CGRect(x:0,y:0,width:160,height:60))
                reader.view.addSubview(parent);parent.addSubview(bottom);bottom.translatesAutoresizingMaskIntoConstraints=true;reader.view.layoutIfNeeded();parent.layoutIfNeeded();bottom.setButtons([bottomBack,bottomForward]+(0..<8).map {_ in UIButton()}+[bottomPlay])
                if web { html.startStopButton=play;html.skipBackwardButtonItem=backward;html.skipForwardButtonItem=forward;html.bottomStartStopButton=bottomPlay;html.bottomSkipBackwardButton=bottomBack;html.bottomSkipForwardButton=bottomForward;html.bottomButtonBar=bottom }
                else { normal.startStopButton=play;normal.skipBackwardButtonItem=backward;normal.skipForwardButtonItem=forward;normal.bottomStartStopButton=bottomPlay;normal.bottomSkipBackwardButton=bottomBack;normal.bottomSkipForwardButton=bottomForward;normal.bottomButtonBar=bottom }
                for playing in [true,false,true] {
                    if web { html.applyReaderPlaybackControls(playing:playing) } else { normal.applyReaderPlaybackControls(playing:playing) }
                    for button in [backward,forward,bottomBack,bottomForward] { XCTAssertEqual(button.isEnabled,playing) }
                    let actions=try XCTUnwrap(more.menu?.children.compactMap {$0 as? UIAction})
                    XCTAssertEqual(actions[0].attributes.contains(.disabled),!playing);XCTAssertEqual(actions[1].attributes.contains(.disabled),!playing)
                    XCTAssertEqual(actions[2].title,NSLocalizedString(playing ? "SpeechViewController_Stop":"SpeechViewController_Speak",comment:""))
                    let lower=try XCTUnwrap(bottom.subviews.flatMap {$0.subviews}.compactMap {$0 as? UIButton}.first {$0.menu != nil})
                    let lowerActions=try XCTUnwrap(lower.menu?.children.compactMap {$0 as? UIAction})
                    XCTAssertEqual(lowerActions.first {$0.title == "Back"}?.attributes.contains(.disabled),!playing)
                    XCTAssertEqual(lowerActions.first {$0.title == "Forward"}?.attributes.contains(.disabled),!playing)
                }
            }
        }
    }
}

final class ActivityIndicatorPlacementTest: XCTestCase {
    func testShortAndHiddenStatusBarsUseTheRightOnPortraitPhones() {
        for width: CGFloat in [320,375,393,440] {
            let bounds=CGRect(x:0,y:0,width:width,height:852)
            for height: CGFloat in [0,20,24] {
                let frame=ActivityIndicatorPlacement.frame(bounds:bounds,safeArea:.init(top:height == 0 ? 59 : height,left:0,bottom:0,right:0),statusBarHeight:height)
                XCTAssertGreaterThan(frame.midX,bounds.midX)
                XCTAssertEqual(frame.maxX,bounds.maxX-16)
                XCTAssertEqual(frame.minY,2)
                XCTAssertTrue(bounds.contains(frame))
            }
        }
    }
    func testPortraitAndLandscapeRespectHorizontalSafeArea() {
        for bounds in [CGRect(x:10,y:20,width:320,height:568),CGRect(x:10,y:20,width:568,height:320)] {
            for status: CGFloat in [0,20,54] {
                let safe=UIEdgeInsets(top:20,left:23,bottom:0,right:17)
                let frame=ActivityIndicatorPlacement.frame(bounds:bounds,safeArea:safe,statusBarHeight:status)
                XCTAssertGreaterThan(frame.midX,bounds.midX)
                XCTAssertGreaterThanOrEqual(frame.minX,bounds.minX+safe.left+8)
                XCTAssertLessThanOrEqual(frame.maxX,bounds.maxX-safe.right-8)
                XCTAssertTrue(bounds.contains(frame))
            }
        }
    }
    func testDuoDedicatedPortraitAndLandscapePlacementsRemainUnchanged() {
        let cases: [(CGSize,CGPoint)] = [
            (CGSize(width:466,height:678),CGPoint(x:334,y:40)),
            (CGSize(width:678,height:466),CGPoint(x:616,y:46)),
            (CGSize(width:744,height:1133),CGPoint(x:682,y:24)),
            (CGSize(width:1133,height:744),CGPoint(x:1071,y:14))
        ]
        for (size,origin) in cases {
            let bounds=CGRect(origin:.zero,size:size)
            let frame=ActivityIndicatorPlacement.frame(bounds:bounds,safeArea:.init(top:0,left:0,bottom:34,right:84),statusBarHeight:2)
            XCTAssertEqual(frame,CGRect(origin:origin,size:CGSize(width:40,height:3)))
            XCTAssertGreaterThan(frame.midX,bounds.midX);XCTAssertTrue(bounds.contains(frame))
        }
    }
    func testIPadStillUsesTheRightAtItsTopSafeArea() {
        let frame=ActivityIndicatorPlacement.frame(bounds:CGRect(x:0,y:0,width:834,height:1210),safeArea:.init(top:24,left:0,bottom:25,right:0),statusBarHeight:24,isPad:true)
        XCTAssertEqual(frame,CGRect(x:778,y:19,width:40,height:3))
    }
    func testSmallBoundsShrinkTheIndicatorInsteadOfOverflowing() {
        for bounds in [CGRect(x:0,y:0,width:40,height:20),CGRect(x:5,y:7,width:12,height:2),.zero] {
            let frame=ActivityIndicatorPlacement.frame(bounds:bounds,safeArea:.init(top:20,left:10,bottom:0,right:10),statusBarHeight:20)
            XCTAssertGreaterThanOrEqual(frame.minX,bounds.minX);XCTAssertLessThanOrEqual(frame.maxX,bounds.maxX)
            XCTAssertGreaterThanOrEqual(frame.minY,bounds.minY);XCTAssertLessThanOrEqual(frame.maxY,bounds.maxY)
            XCTAssertGreaterThanOrEqual(frame.width,0);XCTAssertLessThanOrEqual(frame.width,40)
        }
    }
}

final class SystemVoiceSelectionTest: XCTestCase {
    private typealias C = SystemVoiceSelection.Candidate
    private let voices = [C(identifier:"ja-default",language:"ja-JP",quality:1),
        C(identifier:"ja-enhanced",language:"ja-JP",quality:2), C(identifier:"ja-premium-b",language:"ja-JP",quality:3),
        C(identifier:"ja-premium-a",language:"ja-JP",quality:3), C(identifier:"en-us-default",language:"en-US",quality:1),
        C(identifier:"en-gb-premium",language:"en-GB",quality:3), C(identifier:"fr-premium",language:"fr-FR",quality:3)]
    func testQualityWithinExactLanguageAndDeterministicTie() {
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"ja_JP"),"ja-premium-a")
        XCTAssertEqual(SystemVoiceSelection.select(Array(voices.reversed()),language:"ja-JP"),"ja-premium-a")
        XCTAssertEqual(SystemVoiceSelection.select(voices.filter { $0.quality < 3 },language:"ja"),"ja-enhanced")
    }
    func testValidExplicitChoiceIsPreservedEvenWhenLowerQualityOrDifferentLocale() {
        XCTAssertEqual(SystemVoiceSelection.select(voices,preferredIdentifier:"ja-default",language:"ja-JP"),"ja-default")
        XCTAssertEqual(SystemVoiceSelection.select(voices,preferredIdentifier:"fr-premium",language:"ja-JP"),"fr-premium")
    }
    func testMissingExplicitIDUsesTargetLanguageNotAnotherSystemLanguage() {
        XCTAssertEqual(SystemVoiceSelection.select(voices,preferredIdentifier:"removed",language:"en-US",systemDefaultIdentifier:"ja-default"),"en-us-default")
        XCTAssertEqual(SystemVoiceSelection.select(voices,preferredIdentifier:"removed",language:"ja-JP",systemDefaultIdentifier:"fr-premium"),"ja-premium-a")
    }
    func testExactLocalePrecedesOtherRegionsQualityThenBaseLanguage() {
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"en_US"),"en-us-default")
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"en-CA"),"en-gb-premium")
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"en"),"en-gb-premium")
    }
    func testScriptPrecedesOtherScriptWhenRegionUnavailable() {
        let data=[C(identifier:"traditional",language:"zh-Hant-HK",quality:1),C(identifier:"simplified",language:"zh-Hans-CN",quality:3)]
        XCTAssertEqual(SystemVoiceSelection.select(data,language:"zh_Hant_TW"),"traditional")
    }
    func testNoRequestedLanguageUsesSystemLanguageAndItsBestQuality() {
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:nil,systemDefaultIdentifier:"ja-default"),"ja-premium-a")
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"  ",systemDefaultIdentifier:"en-us-default"),"en-us-default")
    }
    func testUnavailableLanguageUsesSystemLanguageThenDeterministicInventoryFallback() {
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"ko-KR",systemDefaultIdentifier:"ja-default"),"ja-premium-a")
        XCTAssertEqual(SystemVoiceSelection.select(voices,language:"ko-KR",systemDefaultIdentifier:"removed"),"en-gb-premium")
        XCTAssertEqual(SystemVoiceSelection.select(Array(voices.reversed()),language:nil),"en-gb-premium")
    }
    func testEmptyInventoryAndEmptyIdentifiersDoNotInventVoice() {
        XCTAssertNil(SystemVoiceSelection.select([],preferredIdentifier:"removed",language:"ja-JP",systemDefaultIdentifier:"missing"))
        XCTAssertNil(SystemVoiceSelection.select([C(identifier:"",language:"ja-JP",quality:3)],language:"ja-JP"))
    }
    func testLanguageNormalization() {
        XCTAssertEqual(SystemVoiceSelection.normalizedLanguage(" JA_jp@calendar=japanese "),"ja-jp")
        XCTAssertEqual(SystemVoiceSelection.normalizedLanguage(nil),"")
    }
    func testStandardFallbackStopsSelfCycleAndRepeatedStandardAttempts() {
        let a=SystemVoiceSelection.Identity(engine:"IRODORI",identifier:"irodori")
        let b=SystemVoiceSelection.Identity(engine:"VOICEVOX",identifier:"2")
        XCTAssertFalse(SystemVoiceSelection.shouldTryStandard(requested:a,standard:a,alreadyTried:false,isAvailable:{ _ in true }))
        XCTAssertTrue(SystemVoiceSelection.shouldTryStandard(requested:a,standard:b,alreadyTried:false,isAvailable:{ _ in true }))
        XCTAssertFalse(SystemVoiceSelection.shouldTryStandard(requested:b,standard:a,alreadyTried:true,isAvailable:{ _ in true }))
        XCTAssertFalse(SystemVoiceSelection.shouldTryStandard(requested:a,standard:nil,alreadyTried:false,isAvailable:{ _ in true }))
        XCTAssertFalse(SystemVoiceSelection.shouldTryStandard(requested:a,standard:b,alreadyTried:false,isAvailable:{ _ in false }))
    }
    func testCurrentInventoryInvalidIDAndExplicitChoice() throws {
        SystemVoiceSelection.invalidate()
        let alive=AVSpeechSynthesisVoice.speechVoices()
        guard !alive.isEmpty else { throw XCTSkip("No system inventory exposed by this simulator") }
        let expected=SystemVoiceSelection.select(alive.map { C(identifier:$0.identifier,language:$0.language,quality:$0.quality.rawValue) },language:"en-US",systemDefaultIdentifier:AVSpeechSynthesisVoice().identifier)
        let selected=try XCTUnwrap(SystemVoiceSelection.voice(preferredIdentifier:"invalid-removed-id",language:"en-US"))
        XCTAssertEqual(selected.identifier,expected)
        if alive.contains(where: { $0.language == "en-US" }) { XCTAssertEqual(selected.language,"en-US") }
        XCTAssertEqual(SystemVoiceSelection.voice(language:nil)?.identifier,
                       SystemVoiceSelection.voice(language:Locale.current.identifier)?.identifier)
        XCTAssertEqual(SystemVoiceSelection.voice(language:" ")?.identifier,
                       SystemVoiceSelection.voice(language:Locale.current.identifier)?.identifier)
        let explicit=alive[0]
        XCTAssertEqual(SystemVoiceSelection.voice(preferredIdentifier:explicit.identifier,language:"xx-invalid")?.identifier,explicit.identifier)
        let speaker=Speaker(); speaker.SetVoiceWith(identifier:"invalid-removed-id",language:"en-US")
        XCTAssertEqual(speaker.voice.identifier,selected.identifier)
        let multi=MultiVoiceSpeaker(); XCTAssertEqual(multi.getVoice(voiceIdentifier:"invalid-removed-id",fallbackLocale:"en-US").identifier,selected.identifier)
        XCTAssertEqual(RealmSpeakerSetting.GuessBestVoiceIdentifier(language:"en-US"),expected)
        print("SYSTEM_VOICE_SELECTION_OBSERVATION count=\(alive.count) locale=\(selected.language) quality=\(selected.quality.rawValue)")
    }
    func testInvalidStandardEngineUsesSystemWithoutRecursion() throws {
        let root=VoicevoxSpeaker(styleId:IrodoriConfiguration.styleID); root.fallbackLanguage="en-US"
        let missing=SpeakerSetting(type:"UNKNOWN",voiceIdentifier:"missing")
        let result=try XCTUnwrap(root.makeFallbackSpeaker(standard:missing) as? Speaker)
        if AVSpeechSynthesisVoice.speechVoices().contains(where: { $0.language == "en-US" }) { XCTAssertEqual(result.voice.language,"en-US") }
        let same=SpeakerSetting(type:"IRODORI",voiceIdentifier:"irodori")
        XCTAssertTrue(root.makeFallbackSpeaker(standard:same) is Speaker)
        root.allowsStandardFallback=false
        XCTAssertTrue(root.makeFallbackSpeaker(standard:same) is Speaker)
    }
    func testValidExplicitSystemStandardIsRetained() throws {
        guard let voice=AVSpeechSynthesisVoice.speechVoices().first else { throw XCTSkip("No system inventory") }
        let root=VoicevoxSpeaker(styleId:0); root.fallbackLanguage="xx-invalid"
        let profile=SpeakerSetting(type:"AVSpeechSynthesizer",voiceIdentifier:voice.identifier,locale:voice.language)
        let chosen=try XCTUnwrap(root.makeFallbackSpeaker(standard:profile) as? Speaker)
        XCTAssertEqual(chosen.voice.identifier,voice.identifier)
    }
}


final class NewSpeakerInitialRateTest: XCTestCase {
    private func realm() throws -> Realm {
        try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
    }
    private func seed(_ db: Realm) throws -> (RealmSpeakerSetting, RealmGlobalState) {
        let standard = RealmSpeakerSetting(); standard.name = "standard-fixture"; standard.rate = 0.87
        standard.pitch = 1.8; standard.volume = 0.2; standard.type = "IRODORI"; standard.voiceIdentifier = "different-voice"
        standard.locale = "en-US"; standard.irodoriFallbackVoiceIdentifier = "different-fallback"
        let global = RealmGlobalState(); global.defaultSpeakerID = standard.name
        try db.write { db.add(standard); db.add(global) }
        return (standard, global)
    }
    func testActualDefaultRateOnlyIsCopiedRatherThanMostRecentlyCreated() throws {
        let db = try realm(); let (standard, _) = try seed(db)
        let recent = try RealmSpeakerSetting.create(realm: db, displayName: "recent")
        try db.write { recent.rate = 0.2 }
        let baseline = RealmSpeakerSetting()
        // Explicitly created settings are AI candidates; raw persisted defaults
        // stay off for existing data. Neither value is inherited from standard.
        baseline.aiVoiceCandidate = true
        let added = try RealmSpeakerSetting.create(realm: db, displayName: "added", inheritingDefaultRate: true)
        XCTAssertEqual(added.rate, 0.87)
        XCTAssertNotNil(UUID(uuidString: added.name)); XCTAssertEqual(added.displayName, "added")
        for property in added.objectSchema.properties where !["name", "displayName", "rate", "createdDate"].contains(property.name) {
            XCTAssertEqual(added.value(forKey: property.name) as? NSObject, baseline.value(forKey: property.name) as? NSObject, property.name)
        }
        XCTAssertEqual(standard.rate, 0.87); XCTAssertEqual(standard.pitch, 1.8); XCTAssertEqual(standard.voiceIdentifier, "different-voice")
        XCTAssertEqual(recent.rate, 0.2)
    }
    func testRateIsASnapshotAndEachCreationReadsCurrentDefault() throws {
        let db = try realm(); let (standard, global) = try seed(db)
        let first = try RealmSpeakerSetting.create(realm: db, displayName: "first", inheritingDefaultRate: true)
        try db.write { standard.rate = 0.7 }
        XCTAssertEqual(first.rate, 0.87)
        let other = try RealmSpeakerSetting.create(realm: db, displayName: "other")
        try db.write { other.rate = 0.6; global.defaultSpeakerID = other.name }
        let second = try RealmSpeakerSetting.create(realm: db, displayName: "second", inheritingDefaultRate: true)
        XCTAssertEqual(second.rate, 0.6); XCTAssertEqual(first.rate, 0.87)
        try db.write { second.rate = 0.4 }
        XCTAssertEqual(other.rate, 0.6); XCTAssertEqual(standard.rate, 0.7)
    }
    func testAbsentMissingDeletedAndInvalidDefaultUseOrdinarySafeRate() throws {
        let db = try realm(); let safe = RealmSpeakerSetting().rate
        XCTAssertEqual(try RealmSpeakerSetting.create(realm: db, displayName: "no-global", inheritingDefaultRate: true).rate, safe)
        let (standard, global) = try seed(db)
        try db.write { global.defaultSpeakerID = "missing" }
        XCTAssertEqual(try RealmSpeakerSetting.create(realm: db, displayName: "missing", inheritingDefaultRate: true).rate, safe)
        try db.write { global.defaultSpeakerID = standard.name; standard.isDeleted = true }
        XCTAssertEqual(try RealmSpeakerSetting.create(realm: db, displayName: "deleted", inheritingDefaultRate: true).rate, safe)
        for (index, invalid) in [Float.nan, .infinity, -1, 2].enumerated() {
            try db.write { standard.isDeleted = false; standard.rate = invalid }
            XCTAssertEqual(try RealmSpeakerSetting.create(realm: db, displayName: "invalid-\(index)", inheritingDefaultRate: true).rate, safe)
        }
    }
    func testOtherCreationCallersKeepTheirPreviousDefaultsAndValidationIsUnchanged() throws {
        let db = try realm(); let (standard, _) = try seed(db)
        XCTAssertEqual(try RealmSpeakerSetting.create(realm: db, displayName: "ordinary").rate, RealmSpeakerSetting().rate)
        let count = db.objects(RealmSpeakerSetting.self).count
        XCTAssertThrowsError(try RealmSpeakerSetting.create(realm: db, displayName: "ordinary", inheritingDefaultRate: true))
        XCTAssertThrowsError(try RealmSpeakerSetting.create(realm: db, displayName: " ", inheritingDefaultRate: true))
        XCTAssertEqual(db.objects(RealmSpeakerSetting.self).count, count); XCTAssertEqual(standard.rate, 0.87)
    }
    func testExistingWriteTransactionAlsoCopiesTheCurrentDefault() throws {
        let db = try realm(); let (standard, _) = try seed(db)
        try db.write {
            standard.rate = 0.78
            let created = try RealmSpeakerSetting.create(realm: db, displayName: "inside-write", inheritingDefaultRate: true)
            XCTAssertEqual(created.rate, 0.78)
        }
    }
}


final class IrodoriFallbackRateTest: XCTestCase {
    func testApprovedMeanCubicEndpointsAndRepresentativeRate() {
        for rate: Float in [-1, 0, 0.1, 0.2, 0.3] { XCTAssertEqual(IrodoriFallbackRate.systemRate(from: rate), 0) }
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: 0.75), 0.6999497, accuracy: 0.000001)
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: 1), 0.93438786, accuracy: 0.000001)
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: 2), IrodoriFallbackRate.systemRate(from: 1))
    }
    func testMonotonicBoundedAndInvalidInputsAreFinite() {
        var previous: Float = 0
        for step in 0...10000 {
            let value = IrodoriFallbackRate.systemRate(from: Float(step)/10000)
            XCTAssertGreaterThanOrEqual(value, previous); XCTAssertTrue(value.isFinite)
            XCTAssertGreaterThanOrEqual(value, 0); XCTAssertLessThanOrEqual(value, 1); previous = value
        }
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: .nan), IrodoriFallbackRate.systemRate(from: AVSpeechUtteranceDefaultSpeechRate))
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: .infinity), IrodoriFallbackRate.systemRate(from: 1))
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: -.infinity), 0)
    }
    func testSystemOnlyAdmissionLeavesPrimaryAVAndBufferedEnginesUnchanged() {
        let system = Speaker()
        for type in ["AVSpeechSynthesizer", "VOICEVOX", "UNKNOWN"] {
            IrodoriFallbackRate.apply(to: system, requestedType: type, mainRate: 0.75)
            XCTAssertEqual(system.rate, 0.75)
        }
        // Same shared queue configuration is used on unsupported targets that choose Speaker directly.
        IrodoriFallbackRate.apply(to: system, requestedType: "IRODORI", mainRate: 0.75)
        XCTAssertEqual(system.rate, IrodoriFallbackRate.systemRate(from: 0.75))
        let buffered = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
        IrodoriFallbackRate.apply(to: buffered, requestedType: "IRODORI", mainRate: 0.75)
        XCTAssertEqual(buffered.rate, 0.75)
    }
    func testBufferedDemandFallbackConvertsOnceAfterTemporaryMultiplier() throws {
        let buffered = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
        buffered.pitch = 1.12; buffered.volume = 0.4; buffered.delay = 0.2
        for effective: Float in [0, 0.3, 0.75, min(0.75*1.2, 1), min(0.75*2, 1)] {
            buffered.rate = effective
            let system = try XCTUnwrap(buffered.makeConfiguredFallbackSpeaker() as? Speaker)
            XCTAssertEqual(system.rate, IrodoriFallbackRate.systemRate(from: effective), accuracy: 0.000001)
            XCTAssertEqual(buffered.rate, effective)
            XCTAssertEqual(system.pitch, 1.12, accuracy: 0.0001); XCTAssertEqual(system.volume, 0.4, accuracy: 0.0001); XCTAssertEqual(system.delay, 0.2)
        }
        XCTAssertEqual(VoicevoxSpeaker.irodoriFailureAction(error: CancellationError(), usesSystemVoice: true), .cancel)
    }
    func testVoicevoxFallbackAndItsNestedStandardEngineKeepOldRate() throws {
        let vv = VoicevoxSpeaker(styleId: 0); vv.rate = 0.75
        let supplied = SpeakerSetting(type: "AVSpeechSynthesizer", voiceIdentifier: "missing-system-fixture")
        XCTAssertEqual(vv.makeConfiguredFallbackSpeaker(standard: supplied).rate, 0.75)
        // VOICEVOX -> standard Irodori -> AV must not inherit an Irodori-origin correction.
        let nested = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
        nested.appliesIrodoriFallbackRateCorrection = false; nested.rate = 0.75
        XCTAssertEqual(nested.makeConfiguredFallbackSpeaker().rate, 0.75)
    }
    private final class PreviewSpy: Speaker {
        var spoken: [String] = []
        var stops = 0
        override func Speech(text: String) { spoken.append(text) }
        override func Stop() { stops += 1 }
    }
    @MainActor func testExistingPreviewUsesSameRateAndTextAndStopsOnLeavingWithoutMutation() throws {
        let config = Realm.Configuration(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration: config) {
            let db = try Realm(configuration: config)
            let setting = RealmSpeakerSetting(); setting.name = "fallback-rate-preview-fixture"; setting.type = "IRODORI"; setting.rate = 0.75
            setting.pitch = 1.1; setting.volume = 0.4; setting.irodoriFallbackVoiceIdentifier = "missing-system-fixture"
            try db.write { db.add(setting) }
            let spy = PreviewSpy()
            let controller = IrodoriSystemFallbackViewController(speakerID: setting.name, previewText: "同じ確認文です。", preview: spy)
            controller.loadViewIfNeeded()
            let index = IndexPath(row: 0, section: 1)
            XCTAssertTrue(controller.tableView(controller.tableView, cellForRowAt: index).isUserInteractionEnabled)
            controller.tableView(controller.tableView, didSelectRowAt: index)
            let buffered = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID); buffered.rate = setting.rate
            XCTAssertEqual(spy.rate, buffered.makeConfiguredFallbackSpeaker().rate)
            XCTAssertEqual(spy.spoken, ["同じ確認文です。"])
            XCTAssertEqual(spy.pitch, setting.pitch); XCTAssertEqual(spy.volume, setting.volume)
            let before = spy.stops; controller.viewWillDisappear(false); XCTAssertGreaterThan(spy.stops, before)
            XCTAssertEqual(setting.rate, 0.75); XCTAssertEqual(setting.irodoriFallbackVoiceIdentifier, "missing-system-fixture")
            XCTAssertEqual(db.objects(RealmSpeakerSetting.self).count, 1)
        }
    }
}

final class IrodoriFourSpeedRateTest: XCTestCase {
    func testPhysicalEndpointsBreakpointAndInvalidValues() {
        let cases: [(Float, Float)] = [(0, 1.0/32), (0.3, 0.6), (0.5, 1), (0.75, 2.5), (1, 4), (-1, 1.0/32), (2, 4)]
        for (x, expected) in cases { XCTAssertEqual(IrodoriPlaybackRate.multiplier(from: x), expected, accuracy: 0.000001) }
        XCTAssertEqual(IrodoriPlaybackRate.multiplier(from: .nan), 1)
        XCTAssertEqual(IrodoriPlaybackRate.multiplier(from: .infinity), 4)
        XCTAssertEqual(IrodoriPlaybackRate.multiplier(from: -.infinity), 1.0/32)
        var previous: Float = 0
        for step in 0...10000 {
            let v = IrodoriPlaybackRate.multiplier(from: Float(step)/10000)
            XCTAssertGreaterThanOrEqual(v, previous); previous = v
        }
    }
    func testAcceptedCubicIsRebasedOnPhysicalRateAndHighKnotsAreContinuous() {
        XCTAssertEqual(IrodoriFallbackRate.systemRate(from: 0.5), 0.351278, accuracy: 0.000001)
        XCTAssertEqual(IrodoriFallbackRate.systemRate(fromMultiplier: 1.5), 0.5545338, accuracy: 0.000001)
        XCTAssertEqual(IrodoriFallbackRate.systemRate(fromMultiplier: 2), 0.62262, accuracy: 0.000001)
        for m: Float in [2, 2.5, 3, 3.5] {
            XCTAssertEqual(IrodoriFallbackRate.systemRate(fromMultiplier: m - 0.000001), IrodoriFallbackRate.systemRate(fromMultiplier: m + 0.000001), accuracy: 0.00001)
        }
    }
    func testDurationEstimateUsesSamePhysicalMultiplierAndVoicevoxIsUnchanged() {
        for x: Float in [0, 0.5, 0.75, 1] {
            XCTAssertEqual(StorySpeaker.shared.SpeechRateToCharCountInSecond(rate: x, type: "IRODORI"), 6.5 * IrodoriPlaybackRate.multiplier(from: x), accuracy: 0.00001)
            XCTAssertEqual(StorySpeaker.shared.SpeechRateToCharCountInSecond(rate: x, type: "VOICEVOX"), 6.5 * max(0.01, x / 0.5), accuracy: 0.00001)
        }
    }
    func testEngineSwitchAndTemporaryEffectiveSliderDoNotDoubleConvert() {
        let i = VoicevoxSpeaker(styleId: IrodoriConfiguration.styleID)
        let v = VoicevoxSpeaker(styleId: 2)
        for x: Float in [0, 0.5, 0.75, 1, 0.5] {
            i.rate = x; v.rate = x
            XCTAssertEqual(i.playbackMultiplier, IrodoriPlaybackRate.multiplier(from: x))
            XCTAssertEqual(v.playbackMultiplier, max(1.0/32, x/0.5))
            XCTAssertEqual(i.rate, x); XCTAssertEqual(v.rate, x)
        }
        // Existing temporary multiplier adjusts the slider, before engine-specific scale.
        i.rate = min(Float(0.5) * 1.5, 1)
        XCTAssertEqual(i.playbackMultiplier, 2.5)
        XCTAssertEqual(i.makeConfiguredFallbackSpeaker().rate, IrodoriFallbackRate.systemRate(fromMultiplier: i.playbackMultiplier))
        i.appliesIrodoriFallbackRateCorrection = false
        XCTAssertEqual(i.playbackMultiplier, 1.5) // VOICEVOX-origin nested standard fallback.
    }
}
